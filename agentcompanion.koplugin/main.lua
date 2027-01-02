-- T3 Kindle companion plugin for KOReader.
-- Talks to the PC-side Kindle Companion server (companion.py).
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local ButtonTable = require("ui/widget/buttontable")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local GestureRange = require("ui/gesturerange")
local Geom = require("ui/geometry")
local FrameContainer = require("ui/widget/container/framecontainer")
local Device = require("device")
local Screen = Device.screen
local Font = require("ui/font")
local Blitbuffer = require("ffi/blitbuffer")
local Dispatcher = require("dispatcher")
local logger = require("logger")
local http = require("socket.http")
local ltn12 = require("ltn12")
local json = require("json")
local _ = require("gettext")
local _unpack = table.unpack or unpack

-- Keep transport and deferred callbacks bound to one machine for their lifetime.
-- Only the outer plugin registers with KOReader. Sessions share widget imports.
local function newSession()
local AgentCompanion = WidgetContainer:extend{
    name = "agentcompanion",
    is_doc_only = false,
}

-- Fallback PC companion addresses tried in order when config.lua has
-- no base_url. Fill these with YOUR PC's LAN addresses + token (the
-- same token as token.txt next to companion.py), one per network your
-- PC appears on, e.g.:
--   "http://192.168.1.50:8765/YOUR_TOKEN",
local FALLBACK_BASES = {
}
local BASE_URLS = {}
local _good_base

-- Separate local files by connection without putting the token in filenames.
-- These checksums distinguish profiles. They are not authentication.
local function storage_prefix(identity)
    local a, b = 5381, 17
    for i = 1, #identity do
        local c = identity:byte(i)
        a = (a * 33 + c) % 2147483647
        b = (b * 65599 + c) % 2147483629
    end
    return string.format("%08x%08x-", a, b)
end
-- Optional Tailscale userspace proxy (config.lua: proxy = "http://127.0.0.1:1056").
-- When set, requests go through that proxy to the config base_url (the
-- PC's tailnet address); LAN bases are tried without the proxy only when
-- the proxy connection itself is refused (tailnet daemon down).
local _proxy = nil
local _proxy_bases = nil

-- Numeric coercion for companion-supplied counts/percentages: a stray
-- string/bool/table from the server must not kill screens with arithmetic.
local function num(x)
    return tonumber(x) or 0
end

-- Strip ANSI escapes and control bytes (except \n\t) from agent text so
-- colored tool output cannot break TextBoxWidget layout or render tofu.
-- Fast path: one find over the union class; when nothing matches, all
-- three gsubs below are identity, so clean text skips 3 full scans.
local function sanitize_text(s)
    s = tostring(s or "")
    if not s:find("[%z\1-\8\11\12\14-\31\127]") then
        return s
    end
    s = s:gsub("\27%[[0-9;]*[A-Za-z]", "")
    s = s:gsub("\27%][^\27]*", "")
    s = s:gsub("[%z\1-\8\11\12\14-\31\127]", "")
    return s
end

-- Codepoint-aware truncation (byte cuts can split multibyte characters).
local function trunc_cp(s, maxc)
    s = tostring(s or "")
    local count, i, n = 0, 1, #s
    while i <= n do
        local b = s:byte(i)
        local step = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
        count = count + 1
        if count > maxc then
            return s:sub(1, i - 1) .. "..."
        end
        i = i + step
    end
    return s
end

-- Snooze instants as UTC ISO for the server. os.time() epochs are
-- absolute, so local-clock deltas formatted with "!" (UTC) give the
-- correct instant in any timezone.
local function iso_after(seconds)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() + seconds)
end
local function iso_today_at(hour)
    local now = os.time()
    local d = os.date("*t", now)
    local sod = d.hour * 3600 + d.min * 60 + d.sec
    local delta = hour * 3600 - sod
    if delta <= 0 then
        delta = delta + 86400
    end
    return os.date("!%Y-%m-%dT%H:%M:%SZ", now + delta)
end

-- Plain one-line textbox helper (sidebar/usage rows). The thread
-- screen builds its own because bold markers must activate.
-- R20 cleanup: one builder behind a bold flag. The thread screen
-- passes bold=true and gets the PTF prefix logic (was copied 3x:
-- module tb, thread tb, tb_face). Default alignment stays "left";
-- the thread screen passes align explicitly (nil = TextBoxWidget
-- default "left", same as here).
local function tb(text, size, width, align, face, bold, bgcolor)
    if bold and text and text:find("\239\191\178", 1, true)
        and text:sub(1, 3) ~= "\239\191\177" then
        text = "\239\191\177" .. text
    end
    return TextBoxWidget:new{
        text = text,
        face = face or Font:getFace("cfont", size),
        width = width,
        alignment = align or (bold and nil or "left"),
        bgcolor = bgcolor,
    }
end

-- KOReader scales fonts by the short edge and any user DPI override.
-- Include both orientation and effective scale when reusing painted widgets.
local function compact_layout()
    return Screen:getHeight() < 1100 or Screen:getHeight() < Screen:scaleBySize(700)
end

local function layout_key()
    return table.concat({ Screen:getWidth(), Screen:getHeight(), Screen:scaleBySize(100) }, "x")
end

local function single_line(text, size, width, bold)
    return TextWidget:new{ text = text:gsub("[\r\n]+", " "), face = Font:getFace("cfont", size),
        bold = bold, max_width = width }
end

local function fixed_line(text, size, width, bold)
    local label = single_line(text, size, width, bold)
    return HorizontalGroup:new{ label, HorizontalSpan:new{ width = math.max(0, width - label:getSize().w) } }
end

local function bind_page_keys(widget, previous, following, back)
    local group = Device.input.group
    widget.key_events.T3Previous = { { group.PgBack } }
    widget.key_events.T3Next = { { group.PgFwd } }
    widget.key_events.T3Back = { { group.Back } }
    widget.onT3Previous = function() previous() return true end
    widget.onT3Next = function() following() return true end
    widget.onT3Back = function() back() return true end
end

local function label_box(text, size, width, bold, alignment)
    return TextBoxWidget:new{ text = text, face = Font:getFace("cfont", size),
        width = width, bold = bold, alignment = alignment or "left" }
end

-- R20 cleanup: paint-first stub probe, ONE definition (was a
-- duplicated 5-line block at both call sites with inverted-looking
-- reads). true = scheduleIn ran synchronously (test stub): both
-- paint-first shortcuts must stay off there. Device: deferred, so
-- probe_ran stays false and the shortcuts engage.
local function pf_probe_done(self)
    if self._pfProbeDone == nil then
        local probe_ran = false
        UIManager:scheduleIn(0, function() probe_ran = true end)
        self._pfProbeDone = probe_ran
    end
    return self._pfProbeDone
end

-- Measured height of a widget, or fallback when layout fails.
local function measured_h(w, fallback)
    local ok, size = pcall(function()
        return w:getSize()
    end)
    if ok and type(size) == "table" and size.h and size.h > 0 then
        return size.h
    end
    return fallback
end

-- First entered text of a MultiInputDialog ("" on any failure).
local function dialog_text_of(dialog)
    local ok, fields = pcall(function()
        return dialog:getFields()
    end)
    if ok and type(fields) == "table" and type(fields[1]) == "string" then
        return fields[1]
    end
    return ""
end

-- Sidebar title truncation memo: module-level so it survives across
-- renders (was recreated per showThreads call and never hit).
local _title_trunc_cache = {}
local _title_trunc_n = 0

local _icon_exists_cache = {}
local function icon_exists(path)
    local v = _icon_exists_cache[path]
    if v == nil then
        local fh = io.open(path, "r")
        v = fh ~= nil
        if fh then
            fh:close()
        end
        _icon_exists_cache[path] = v
    end
    return v
end

local function http_json(method, path, body, timeout_sec)
    http.TIMEOUT = timeout_sec or 30
    local last_err = "no address tried"
    local attempts = {}
    if _proxy_bases then
        local proxy_bases = {}
        for _, base in ipairs(_proxy_bases) do
            proxy_bases[#proxy_bases + 1] = base
        end
        if _good_base then
            local good_ok = false
            for _, base in ipairs(_proxy_bases) do
                if base == _good_base then
                    good_ok = true
                end
            end
            if good_ok and proxy_bases[1] ~= _good_base then
                table.insert(proxy_bases, 1, _good_base)
            end
        end
        for _, base in ipairs(proxy_bases) do
            attempts[#attempts + 1] = { base = base, proxy = _proxy }
        end
        -- Fail closed if the Tailscale proxy is unavailable.
    else
        for _, base in ipairs(BASE_URLS) do
            attempts[#attempts + 1] = { base = base, proxy = nil }
        end
    end
    for _, att in ipairs(attempts) do
        local base = att.base
        local sink = {}
        local sink_bytes = 0
        local sink_aborted = false
        local function capped_sink(chunk)
            if chunk then
                sink_bytes = sink_bytes + #chunk
                if sink_bytes > 4194304 then
                    sink_aborted = true
                    return nil
                end
                sink[#sink + 1] = chunk
            end
            return 1
        end
        local origin, token = base:match("^(https?://[^/]+)/([%w%._~%-]+)$")
        if not origin then return nil, "Check the PC address and token in config.lua" end
        local req = {
            url = origin .. path,
            redirect = false,
            method = method,
            sink = capped_sink,
            headers = { Authorization = "Bearer " .. token },
            proxy = att.proxy,
        }
        if body then
            req.source = ltn12.source.string(body)
            req.headers["Content-Type"] = "application/x-www-form-urlencoded"
            req.headers["Content-Length"] = tostring(#body)
        end
        local ok, code = http.request(req)
        local errstr = tostring(code or ""):lower()
        if ok == 1 then
            local body_text = table.concat(sink)
            if code == 401 or code == 403 then
                -- Only retry explicitly configured endpoints.
                if _good_base == base then
                    _good_base = nil
                    last_err = "HTTP " .. tostring(code)
                        .. ": token rejected - update the token in config.lua"
                else
                    return nil, "HTTP " .. tostring(code)
                        .. ": token rejected - update the token in config.lua"
                end
            end
            if not (code == 401 or code == 403) then
            -- R19 QA: latch the good base ONLY after a successful
            -- JSON decode. A captive-portal / wrong-device 200 page
            -- could otherwise poison the active connection, wasting a
            -- probe on it first forever.
            local decoded, derr = json.decode(body_text)
            if _good_base ~= base and decoded then
                _good_base = base
            end
            if decoded then
                if code and type(code) == "number" and code >= 400 then
                    return nil, tostring(decoded.note or ("HTTP " .. code))
                end
                return decoded
            end
            last_err = "Invalid companion response"
            end
        elseif sink_aborted then
            last_err = "Response too large"
        else
            last_err = "HTTP " .. tostring(code)
        end
        if method == "POST" then
            -- Resubmit only on pre-connect refusal (nothing was sent).
            -- Timeout/closed after connecting is ambiguous: the companion
            -- may already be processing, and a retry to another base could
            -- duplicate the message/thread/action.
            if ok == 1 or not errstr:find("refused", 1, true) then
                return nil, last_err .. " (not retried: may already be processing)"
            end
        end
    end
    return nil, last_err
end

local _active_note = nil
local _note_at = 0
local _active_error = nil
local function close_note(force)
    if _active_note then
        -- Fresh notes survive screen reopens: most success paths show
        -- the note then immediately reopen the screen, and closing
        -- here destroyed the feedback within ~0.3s.
        if not force and os.time() - _note_at < 2 then
            return
        end
        pcall(function()
            UIManager:close(_active_note)
        end)
        _active_note = nil
    end
end

local function show_error(text)
    -- No timeout field: InfoMessage only auto-closes when timeout is set
    -- (timeout=0 would schedule an immediate close in Lua). Stays until tapped.
    -- Tracked so repeated errors replace instead of stacking.
    close_note(true)
    if _active_error then
        pcall(function()
            UIManager:close(_active_error)
        end)
        _active_error = nil
    end
    _active_error = InfoMessage:new{ text = text }
    UIManager:show(_active_error)
end

-- Success notes auto-dismiss (T3-style toast); errors stay until tapped.
-- Tracked so a reopened screen can dismiss a lingering note instead of
-- having it eat the first tap over the new screen.
local function show_note(text)
    close_note(true)
    _active_note = InfoMessage:new{ text = text, timeout = 3 }
    _note_at = os.time()
    UIManager:show(_active_note)
end

-- R20 cleanup: the POST-and-note pattern (loading -> POST -> decode
-- resp.ok/note -> land on success -> show_error/show_note) lived in
-- 4 near-identical local copies plus inline clones. One helper;
-- callers pass a landing callback that runs only on resp.ok,
-- matching every previous site. Defined AFTER http_json/show_note
-- so the upvalues resolve (Lua locals are declaration-ordered).
local function post_note(tid, body, on_ok, timeout_sec)
    local loading = InfoMessage:new{ text = _("Working...") }
    UIManager:show(loading)
    local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/action", body, timeout_sec or 60)
    UIManager:close(loading)
    local msg, is_err = nil, false
    if resp and resp.ok == false then
        is_err = true
        msg = tostring(resp.note or "Done")
    elseif resp then
        msg = tostring(resp.note or "Done")
    else
        is_err = true
        msg = _("Action failed: ") .. tostring(rerr)
    end
    if resp and resp.ok and on_ok then
        on_ok()
    end
    if is_err then
        show_error(msg)
    else
        show_note(msg)
    end
    return resp, rerr
end

-- Per-thread compose drafts, persisted next to the plugin settings so a
-- cancelled/accidental close never loses a long-typed message.
local function draft_path(self, key)
    if not key or key == "" then
        return nil
    end
    local safe = tostring(key):gsub("[^%w%-]", function(c)
        return string.format("%%%02X", c:byte())
    end)
    return self._settingsDir .. self._storagePrefix .. "draft-" .. safe .. ".txt"
end

local function save_local_file(path, text)
    if not path then
        return false
    end
    -- Never truncate the last good draft or cache. Buffered writes can fail at close.
    local tmp = path .. ".tmp"
    local fh = io.open(tmp, "w")
    if not fh then
        local dir = path:match("^(.*)/[^/]*$")
        if not dir then return false end
        local ok, lfs = pcall(require, "lfs")
        if not ok then return false end
        lfs.mkdir(dir)
        fh = io.open(tmp, "w")
    end
    if not fh then return false end
    local written = fh:write(text)
    local closed = fh:close()
    if written and closed and os.rename(tmp, path) then return true end
    os.remove(tmp)
    return false
end

-- Sidebar payload persisted to disk so the first open after a
-- KOReader restart paints instantly from the last known list, then
-- refreshes in the background. Titles/projects/statuses only (no
-- message bodies); ignored when older than 6h, self-healing via the
-- normal sync poll.
local SIDEBAR_DISK_TTL = 21600
local function sidebar_disk_path(self)
    if not self.path then
        return nil
    end
    return self._settingsDir .. self._storagePrefix .. "sidebar-cache.json"
end
local function sidebar_disk_save(self, data)
    local path = sidebar_disk_path(self)
    if not path then
        return
    end
    pcall(function()
        local text = json.encode({ at = os.time(), seq = data.seq, payload = data })
        if save_local_file(path, text) then
            self._sidebarDiskSeq = data.seq
            self._sidebarDiskAt = os.time()
        end
    end)
end
local function sidebar_disk_load(self)
    local path = sidebar_disk_path(self)
    if not path then
        return nil
    end
    local fh = io.open(path, "r")
    if not fh then
        return nil
    end
    local text = fh:read("*a")
    fh:close()
    if not text or text == "" then
        return nil
    end
    local ok, wrap = pcall(json.decode, text)
    if not ok or type(wrap) ~= "table" or type(wrap.payload) ~= "table" then
        return nil
    end
    -- R19 QA: validate the payload SHAPE before it can brick the
    -- sidebar. A valid-JSON wrong-shape cache (older plugin version,
    -- hand-edited) re-seeded an ipairs() crash on every cold open
    -- for up to 6h. Same rule as the search path's type check.
    local pl = wrap.payload
    if type(pl.threads) ~= "table" then
        return nil
    end
    if pl.waiting ~= nil and type(pl.waiting) ~= "table" then
        return nil
    end
    if pl.archived ~= nil and type(pl.archived) ~= "table" then
        return nil
    end
    -- R19 QA: reject future timestamps too — a clock set backward
    -- made a stale cache immortal (age went negative forever).
    local age = os.time() - tonumber(wrap.at or 0)
    if age < 0 or age > SIDEBAR_DISK_TTL then
        return nil
    end
    return wrap.payload, wrap.at, wrap.seq
end

-- Models catalog disk cache: a cold synchronous fetch held the UI
-- hostage for ~13s (measured on device). Any cached catalog opens
-- the picker instantly; refreshes happen in the background.
local MODELS_DISK_TTL = 604800
local function models_disk_path(self)
    if not self.path then
        return nil
    end
    return self._settingsDir .. self._storagePrefix .. "models-cache-v2.json"
end
local function models_disk_save(self, data)
    local path = models_disk_path(self)
    if not path then
        return
    end
    pcall(function()
        local text = json.encode({ at = os.time(), payload = data })
        save_local_file(path, text)
    end)
end
local function models_disk_load(self)
    local path = models_disk_path(self)
    if not path then
        return nil
    end
    local fh = io.open(path, "r")
    if not fh then
        return nil
    end
    local text = fh:read("*a")
    fh:close()
    if not text or text == "" then
        return nil
    end
    local ok, wrap = pcall(json.decode, text)
    if not ok or type(wrap) ~= "table" then
        return nil
    end
    local payload = wrap.payload
    if type(payload) ~= "table" and type(wrap.models) == "table" then
        payload = wrap
    end
    if type(payload) ~= "table" then
        return nil
    end
    local at = tonumber(wrap.at or 0)
    if at > 0 and os.time() - at > MODELS_DISK_TTL then
        return nil
    end
    return payload, at
end

-- Short display label for a model catalog entry: server-provided
-- label when present, else the basename of the provider-stripped
-- model path, disambiguated when two entries share a basename.
-- Human display name from a raw model id, mirroring the server's
-- _model_pretty_name so offline caches and thread headers match the
-- picker: strip provider routes, title-case words, keep numbers.
local function _pretty_word(w)
    local low = w:lower()
    if w:match("^[0-9][0-9.%-]*$") then
        return w
    end
    if low:sub(1, 1) == "v" and low:sub(2, 2):match("%d") then
        return "v" .. w:sub(2):lower()
    end
    if low == "gpt" then return "GPT" end
    if low == "llm" then return "LLM" end
    if low == "api" then return "API" end
    if low == "mini" then return "Mini" end
    if w:upper() == w and #w <= 4 then
        return w
    end
    return w:sub(1, 1):upper() .. w:sub(2):lower()
end
local function _pretty_model_name(model)
    local s = tostring(model or ""):gsub("_", "-")
    if s == "" then
        return ""
    end
    if s:match("^[%w.%-]+/[^/]+$") then
        s = s:match("^[%w.%-]+/(.+)$")
    elseif s:match("/") then
        s = s:match("([^/]+)$") or s
    end
    local parts = {}
    for part in s:gmatch("[^%-%s]+") do
        parts[#parts + 1] = part
    end
    -- T3 picker name drops the trailing seat suffix ("... Free").
    if parts[#parts] and parts[#parts]:lower() == "free" then
        parts[#parts] = nil
    end
    local out = {}
    for _, part in ipairs(parts) do
        out[#out + 1] = _pretty_word(part)
    end
    local pretty = table.concat(out, " ")
    return pretty
end

local function model_display_label(m, models)
    if type(m) == "table" then
        local lbl = m.label or m.displayName
        if type(lbl) == "string" and lbl ~= "" then
            return lbl
        end
    end
    local function base_of(mm)
        local s = tostring(mm and mm.model or "")
        local p = tostring(mm and mm.provider or "")
        if p ~= "" and s:sub(1, #p + 1) == p .. "/" then
            s = s:sub(#p + 2)
        end
        return _pretty_model_name(s), s
    end
    local base, stripped = base_of(m)
    if models then
        local dup = false
        for _, o in ipairs(models) do
            if o ~= m and (base_of(o)) == base then
                dup = true
                break
            end
        end
        if dup then
            local mid = stripped:match("^([^/]+)/")
            local plain = stripped:match("([^/]+)$") or stripped
            if mid and mid ~= plain then
                return base .. " (" .. mid .. ")"
            end
            local prov = tostring(m and m.provider or "")
            if prov ~= "" then
                return base .. " (" .. prov .. ")"
            end
        end
    end
    return base
end

-- Usage disk cache: last known usage payloads per period, so the Usage
-- screen paints instantly after a KOReader restart and refreshes behind.
-- Stale copies (up to a day old) show their numbers immediately; the
-- server's stale-while-revalidate cache answers the refresh in ms.
local USAGE_DISK_TTL = 86400
local function usage_disk_path(self)
    if not self.path then
        return nil
    end
    return self._settingsDir .. self._storagePrefix .. "usage-cache.json"
end
local function usage_disk_save(self)
    local path = usage_disk_path(self)
    local cache = self._usageDataCache
    if not path or not cache then
        return
    end
    pcall(function()
        local out = {}
        for k, ent in pairs(cache) do
            if type(k) == "string" and type(ent) == "table" and ent.data
                and type(ent.data.providers) == "table" and not ent.data.updating then
                out[k] = { at = tonumber(ent.at) or 0, data = ent.data }
            end
        end
        save_local_file(path, json.encode(out))
    end)
end
local function usage_disk_load(self)
    if self._usageDiskTried then
        return
    end
    self._usageDiskTried = true
    local path = usage_disk_path(self)
    if not path then
        return
    end
    local fh = io.open(path, "r")
    if not fh then
        return
    end
    local text = fh:read("*a")
    fh:close()
    if not text or text == "" then
        return
    end
    local ok, wrap = pcall(json.decode, text)
    if not ok or type(wrap) ~= "table" then
        return
    end
    local now = os.time()
    local cache = self._usageDataCache or {}
    for k, ent in pairs(wrap) do
        if type(k) == "string" and type(ent) == "table" and ent.data
            and type(ent.data.providers) == "table" and not ent.data.updating then
            local at = tonumber(ent.at) or 0
            if at > 0 and now - at < USAGE_DISK_TTL and not cache[k] then
                cache[k] = { data = ent.data, at = at }
            end
        end
    end
    self._usageDataCache = cache
end

local function draft_read(self, key)
    local path = draft_path(self, key)
    if not path then
        return nil
    end
    local fh = io.open(path, "r")
    if not fh then
        return nil
    end
    local content = fh:read("*a")
    fh:close()
    if content and content ~= "" then
        return content
    end
    return nil
end

local function draft_write(self, key, text)
    return save_local_file(draft_path(self, key), text)
end

local function draft_clear(self, key)
    local path = draft_path(self, key)
    if path then
        pcall(function()
            os.remove(path)
        end)
    end
end

local function form_encode(s)
    return (tostring(s):gsub("([^%w%-%_%.%~])", function(c)
        if c == " " then
            return "+"
        end
        return string.format("%%%02X", string.byte(c))
    end))
end

-- Split text into lines (without trailing empty line handling surprises).
local function split_lines(text)
    local lines = {}
    for line in (tostring(text) .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = line
    end
    return lines
end

-- Split text into chunks of at most max_chars, preferring line boundaries.
-- Hard splits back off to a UTF-8 leading byte so chunks stay valid.
local function split_chunks(text, max_chars, max_lines)
    -- Cap by characters AND lines (24): a newline-dense log dump can be
    -- short in chars yet taller than the screen, trapping the button bar.
    local chunks = {}
    local cur = ""
    local cur_lines = 0
    local function flush()
        if cur ~= "" then
            chunks[#chunks + 1] = cur
            cur = ""
            cur_lines = 0
        end
    end
    for _, line in ipairs(split_lines(text)) do
        if #line > max_chars then
            flush()
            local i = 1
            while i <= #line do
                local j = math.min(i + max_chars - 1, #line)
                while j > i and (line:byte(j + 1) or 0) >= 0x80 and (line:byte(j + 1) or 0) < 0xC0 do
                    j = j - 1
                end
                chunks[#chunks + 1] = line:sub(i, j)
                i = j + 1
            end
        elseif cur == "" then
            cur = line
            cur_lines = 1
        elseif #cur + 1 + #line <= max_chars and cur_lines < (max_lines or 24) then
            cur = cur .. "\n" .. line
            cur_lines = cur_lines + 1
        else
            flush()
            cur = line
            cur_lines = 1
        end
    end
    flush()
    if #chunks == 0 then
        chunks[1] = ""
    end
    return chunks
end

local function estimate_lines(text, chars_per_line)
    local n = 0
    for _, line in ipairs(split_lines(text)) do
        n = n + math.max(1, math.ceil(#line / chars_per_line))
    end
    return n
end

-- R11 readability: glyph-width-weighted line estimate. Byte-count
-- estimates (above) skew with wide/narrow letters (m/W vs i/l), so
-- pages under-fill and get padded with white space. Weight classes
-- approximate average glyph widths at cfont 19pt; partition keeps
-- its safety factor on top. ASCII fast path; non-ASCII bytes count
-- as average width so multibyte text is not over-weighted.
local _EW_WIDE = { m = 1, w = 2, M = 2, W = 3 }
local _EW_NARROW = { i = 1, l = 1, j = 1, f = 2, t = 2, r = 2, I = 1, [" "] = 1, ["."] = 1, [","] = 1, ["'"] = 1 }
local function estimate_wlines(text, chars_per_line)
    local units = 0
    local n = #text
    local i = 1
    while i <= n do
        local c = text:sub(i, i)
        local b = text:byte(i)
        if _EW_WIDE[c] then
            -- Lua parses `units + cond and a or b` as
            -- `(units + cond) and a or b`; add the delta explicitly.
            units = units + ((c == "m" or c == "M") and 1.6 or 1.8)
        elseif _EW_NARROW[c] then
            units = units + 0.55
        elseif b >= 0x80 then
            units = units + 1.0
            -- skip continuation bytes of a multibyte char
            while i <= n do
                local nb = text:byte(i + 1)
                if nb and nb >= 0x80 and nb < 0xC0 then i = i + 1 else break end
            end
        else
            units = units + 1.0
        end
        i = i + 1
    end
    return math.max(1, math.ceil(units / math.max(1, chars_per_line)))
end

-- R14 inline-code word flow (device feedback: inline code was
-- indistinguishable from prose). The server wraps inline code spans
-- in U+FFF4/U+FFF5 markers; bold uses U+FFF2/U+FFF3 (or a whole-line
-- U+FFF2..U+FFF3 span). flow_styled tokenizes into styled words and
-- greedily packs them into lines of TextWidgets (mono for code,
-- bold face for bold, body face otherwise). Returns nil when the
-- text has no code markers so callers keep the single-textbox path
-- (zero regression for plain paragraphs). Word widths are cached
-- per (kind, word); faces are injected by the caller.
local FLOW_ON = "\239\191\180"   -- U+FFF4 code on
local FLOW_OFF = "\239\191\181"  -- U+FFF5 code off
local _flow_wcache = {}
local _flow_wcache_n = 0
local function _flow_word_w(kind, word, face)
    local key = kind .. "|" .. word
    local hit = _flow_wcache[key]
    if hit then return hit end
    local w = #word * 10
    pcall(function()
        local tw = TextWidget:new{ text = word, face = face }
        local sz = tw:getSize()
        if sz and sz.w and sz.w > 0 then w = sz.w end
    end)
    if _flow_wcache[key] == nil and _flow_wcache_n < 4096 then
        _flow_wcache[key] = w
        _flow_wcache_n = _flow_wcache_n + 1
    end
    return w
end

-- Tokenize into { {kind="n"|"b"|"c", text=word-with-trailing-space} }.
local function _flow_tokenize(text, links)
    local toks = {}
    local i, n = 1, #text
    local mode = "n"
    local cur = {}
    local function push_word()
        if #cur == 0 then return end
        toks[#toks + 1] = { kind = mode, text = table.concat(cur) }
        cur = {}
    end
    local function push_space()
        if #cur > 0 then
            toks[#toks + 1] = { kind = mode, text = table.concat(cur) .. " " }
            cur = {}
        elseif #toks > 0 and toks[#toks].kind ~= "nl"
            and toks[#toks].text:sub(-1) ~= " " then
            -- R14d (device-verified): a real source space immediately
            -- after a style marker has no current word to attach to.
            -- Preserve it as its own separator token instead of
            -- collapsing "code_span and" / "lead-in: the" together.
            toks[#toks + 1] = { kind = "n", text = " " }
        end
    end
    while i <= n do
        local tri = text:sub(i, i + 2)
        local _, last, index = text:find("^\238\132\128(%d+)\238\132\129", i)
        if last and links and links[tonumber(index)] then
            push_word()
            local link = links[tonumber(index)]
            toks[#toks + 1] = { kind = "n", text = link.label, link = link }
            i = last + 1
        elseif tri == FLOW_ON then
            push_word()
            mode = "c"
            i = i + 3
        elseif tri == FLOW_OFF then
            push_word()
            mode = "n"
            i = i + 3
        elseif tri == "\239\191\178" then -- U+FFF2 bold on
            push_word()
            if mode == "n" then mode = "b" end
            i = i + 3
        elseif tri == "\239\191\179" then -- U+FFF3 bold off
            push_word()
            if mode == "b" then mode = "n" end
            i = i + 3
        elseif tri == "\239\191\177" then -- U+FFF1 activation, drop
            i = i + 3
        elseif text:sub(i, i) == " " then
            push_space()
            i = i + 1
        elseif text:sub(i, i) == "\n" then
            push_space()
            toks[#toks + 1] = { kind = "nl", text = "\n" }
            i = i + 1
        else
            -- one codepoint
            local b = text:byte(i)
            local step = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
            cur[#cur + 1] = text:sub(i, i + step - 1)
            i = i + step
            -- R14b (device-verified break): break opportunities after
            -- "/" so long URLs wrap at slashes (like TextBoxWidget)
            -- instead of one over-wide token poisoning the group.
            if text:sub(i - step, i - step) == "/" then
                push_word()
            end
        end
    end
    push_space()
    return toks
end

local function flow_styled(text, width, faces, links, tap)
    if not text or (not text:find(FLOW_ON, 1, true) and not (links and text:find("\238\132\128", 1, true))) then
        return nil
    end
    local toks = _flow_tokenize(text, links)
    local face_of = { n = faces.normal, b = faces.bold, c = faces.mono }
    local lines = {}
    local cur_line = {}
    local cur_w = 0
    local function flush_line()
        if #cur_line > 0 then
            lines[#lines + 1] = cur_line
            cur_line = {}
            cur_w = 0
        end
    end
    -- R14b: split any token still wider than the line (one long
    -- slash-free run) into codepoint chunks that fit; without this
    -- a single over-wide HorizontalGroup child shifts/clips the
    -- whole paragraph (device-verified).
    local function split_wide(tk)
        local face = face_of[tk.kind] or faces.normal
        tk._w = _flow_word_w(tk.kind, tk.text, face)
        if tk._w <= width then
            return { tk }
        end
        local out_toks = {}
        local rest = tk.text
        local has_trail_space = rest:sub(-1) == " "
        if has_trail_space then rest = rest:sub(1, -2) end
        while rest ~= "" do
            -- longest codepoint prefix fitting width (binary search)
            local lo, hi = 1, #rest
            local best = 1
            while lo <= hi do
                local mid = math.floor((lo + hi) / 2)
                -- snap mid down to a codepoint boundary
                local m2 = mid
                while m2 > 1 and (rest:byte(m2 + 1) or 0) >= 0x80
                    and (rest:byte(m2 + 1) or 0) < 0xC0 do
                    m2 = m2 - 1
                end
                local piece = rest:sub(1, m2)
                if _flow_word_w(tk.kind, piece, face) <= width then
                    best = m2
                    lo = mid + 1
                else
                    hi = mid - 1
                end
            end
            out_toks[#out_toks + 1] = { kind = tk.kind, text = rest:sub(1, best),
                                       nospace = true }
            rest = rest:sub(best + 1)
        end
        if has_trail_space and #out_toks > 0 then
            out_toks[#out_toks].text = out_toks[#out_toks].text .. " "
            out_toks[#out_toks].nospace = nil
        end
        return out_toks
    end
    local expanded = {}
    for _, tk in ipairs(toks) do
        if tk.kind == "nl" then
            expanded[#expanded + 1] = tk
        else
            for _, st in ipairs(split_wide(tk)) do
                -- R14c (device-verified): punctuation tokens glued to
                -- the previous token ("bold text ," read wrong).
                -- A token starting with ,.!?:; merges onto the prior
                -- token, dropping its trailing space.
                st.link = tk.link
                local first = st.text:sub(1, 1)
                if not st.link and expanded[#expanded] and expanded[#expanded].kind ~= "nl"
                    and (first == "," or first == "." or first == "!"
                        or first == "?" or first == ":" or first == ";") then
                    local prev = expanded[#expanded]
                    prev.text = prev.text:gsub(" $", "") .. st.text
                    prev._w = nil
                else
                    expanded[#expanded + 1] = st
                end
            end
        end
    end
    for _, tk in ipairs(expanded) do
        if tk.kind == "nl" then
            flush_line()
        else
            local face = face_of[tk.kind] or faces.normal
            local w = tk._w or _flow_word_w(tk.kind, tk.text, face)
            if cur_w > 0 and cur_w + w > width then
                flush_line()
            end
            cur_line[#cur_line + 1] = { text = tk.text, face = face, link = tk.link }
            cur_w = cur_w + w
        end
    end
    flush_line()
    if #lines == 0 then
        return nil
    end
    local line_widgets = {}
    for _, lw in ipairs(lines) do
        local kids = {}
        for _, wd in ipairs(lw) do
            local widget = TextWidget:new{ text = wd.text, face = wd.face }
            if wd.link then widget = tap(widget, wd.link) end
            kids[#kids + 1] = widget
        end
        line_widgets[#line_widgets + 1] = HorizontalGroup:new(kids)
    end
    -- R14c (device-verified): VerticalGroup.align defaults to
    -- "center" (verticalgroup.lua:9); chat text must sit flush
    -- left like every other block.
    return VerticalGroup:new{ align = "left", _unpack(line_widgets) }
end

-- KOReader TextBoxWidget inline-bold markers (see tb() in the thread
-- screen): U+FFF2/U+FFF3 delimit bold spans.
local PTF_ON = "\239\191\178"
local PTF_OFF = "\239\191\179"

-- Vertical gap above a markdown block, mirroring T3's rendering:
-- headings get roomy margins, list items sit tight (loose lists,
-- separated by blank lines in the source, get a wider gap like T3),
-- paragraphs and other block transitions get a modest gap.
local function md_block_gap(prev, cur)
    if not prev then
        return 0
    end
    if cur.t == "h" then
        return 18
    end
    if prev.t == "h" then
        return 10
    end
    if (cur.t == "li" or cur.t == "num") and (prev.t == "li" or prev.t == "num") then
        return (cur.loose or prev.loose) and 10 or 5
    end
    return 13
end

-- Heading font size by ATX level (server encodes the level inside
-- the bold markers; old whole-line bold reads as level 2). T3 body
-- is ~14.5px with headings ~1.15-1.35x; 18pt body here scales to.
-- R11 readability: ladder spread so h4-h6 stay distinguishable from
-- body (18 bold) instead of collapsing to it.
local BODY_SIZE = 18
local function heading_size(level)
    level = level or 2
    if level <= 1 then
        return 25
    elseif level == 2 then
        return 22
    elseif level == 3 then
        return 20
    elseif level == 4 then
        return 19
    end
    return 18
end

-- Parse assistant text into T3-style blocks: paragraphs (soft lines
-- joined), disc/numbered list items with lazy continuations, quotes,
-- rules, and headings (the companion wraps ATX headings in one bold
-- span; raw "#" headings are accepted too). Indented code keeps its
-- line breaks.
local function parse_md_blocks(text)
    local blocks = {}
    local cur = nil
    local item = nil
    local function flush()
        cur = nil
        item = nil
    end
    local function push_para(kind, txt)
        if cur and cur.t == kind then
            if kind == "code" then
                cur.text = cur.text .. "\n" .. txt
            else
                cur.text = cur.text .. " " .. txt
            end
        else
            cur = { t = kind, text = txt }
            blocks[#blocks + 1] = cur
        end
        item = nil
    end
    local function start_item(b)
        blocks[#blocks + 1] = b
        item = b
        cur = nil
    end
    local saw_blank = false
    for _, raw in ipairs(split_lines(text or "")) do
        local line = raw:gsub("\r$", "")
        local trimmed = line:match("^%s*(.-)%s*$") or ""
        if trimmed == "" then
            flush()
            saw_blank = true
        else
            -- Loose list: a blank line before an item whose previous
            -- block is also a list item widens the gap (T3-style).
            local loose = saw_blank
            saw_blank = false
            local heading = nil
            local heading_level = nil
            local demoted = false
            local hashes = trimmed:match("^\239\191\178(#+)")
            if hashes then
                -- Server heading encoding: ON + hashes + text + OFF.
                heading_level = math.min(6, #hashes)
                local rest = trimmed:sub(4 + #hashes)
                heading = (rest:sub(-3) == PTF_OFF) and rest:sub(1, -4) or rest
            elseif trimmed:sub(1, 3) == PTF_ON and trimmed:sub(-3) == PTF_OFF
                and not trimmed:sub(4):find(PTF_ON, 1, true) then
                heading_level = 2
                heading = trimmed:sub(4, -4)
            else
                local raw_h, raw_text = trimmed:match("^(#+)%s+(.-)%s*#*$")
                if raw_h then
                    heading_level = math.min(6, #raw_h)
                    heading = raw_text
                end
            end
            if heading then
                -- A whole-line bold sentence is prose, not a heading:
                -- only short lines (<= 12 words) get heading size.
                -- Demote to clean bold prose; the encoded hashes must
                -- never reach the screen (seen on device as "##...").
                local words = 0
                for _w in heading:gmatch("%S+") do
                    words = words + 1
                end
                if words > 12 and heading ~= "" then
                    push_para("p", PTF_ON .. heading .. PTF_OFF)
                    demoted = true
                    heading = nil
                    heading_level = nil
                end
            end
            -- First-non-space-char dispatch (hill-climb): the three
            -- patterns anchor on -,*,• / digit / >, so prose lines
            -- (the common case) skip all three regexes.
            local fc = line:match("^%s*(.)") or ""
            local b_indent, b_text = nil, nil
            local n_indent, n_marker, n_text = nil, nil, nil
            local q_text = nil
            if fc == "-" or fc == "*" or fc == "\226" then
                b_indent, b_text = line:match("^(%s*)[-*•]%s+(.+)$")
            end
            if not b_text and fc:match("%d") then
                n_indent, n_marker, n_text = line:match("^(%s*)(%d+[.)])%s+(.+)$")
            end
            if fc == ">" then
                q_text = line:match("^%s*>%s?(.*)$")
            end
            if heading and heading ~= "" then
                flush()
                blocks[#blocks + 1] = { t = "h", text = heading,
                                        level = heading_level or 2 }
            elseif demoted then
                -- Already emitted as bold prose above; skip the raw line.
            elseif trimmed:match("^%-%-%-+$") or trimmed:match("^===+$")
                or trimmed:match("^___+$") or trimmed:match("^%- %-( %-)+$") then
                flush()
                blocks[#blocks + 1] = { t = "hr", text = "" }
            elseif b_text then
                local exp = (b_indent:gsub("\t", "    "))
                b_text = b_text:gsub("^%[[xX ]%]%s+", "")
                local prev_b = blocks[#blocks]
                start_item({ t = "li", text = b_text, loose = loose
                             and prev_b ~= nil and (prev_b.t == "li" or prev_b.t == "num")
                             and true or nil,
                             level = math.min(3, math.floor(#exp / 2)) })
            elseif n_text then
                local exp = (n_indent:gsub("\t", "    "))
                local prev_b = blocks[#blocks]
                start_item({ t = "num", text = n_text, marker = n_marker, loose = loose
                             and prev_b ~= nil and (prev_b.t == "li" or prev_b.t == "num")
                             and true or nil,
                             level = math.min(3, math.floor(#exp / 2)) })
            elseif q_text then
                push_para("q", q_text)
            elseif item then
                item.text = item.text .. " " .. trimmed
            elseif cur and cur.t == "q" then
                cur.text = cur.text .. " " .. trimmed
            elseif line:sub(1, 4) == "    " or line:sub(1, 1) == "\t" then
                push_para("code", line:sub(line:sub(1, 1) == "\t" and 2 or 5))
            else
                push_para("p", trimmed)
            end
        end
    end
    return blocks
end

-- Regroup assistant blocks into paging chunks of at most ~7
-- estimated lines so subpage partitioning can fill the screen
-- instead of breaking before a tall coarse chunk (half-empty
-- pages). Oversized paragraphs/items split at word boundaries;
-- continuations re-join into the same block when re-parsed.
local function assistant_chunks(text)
    local blocks = parse_md_blocks(text)
    if #blocks == 0 then
        return { text or "" }
    end
    local function est_lines(b)
        if b.t == "code" then
            return #split_lines(b.text)
        elseif b.t == "h" then
            return math.max(1, math.ceil(#b.text / 55))
        elseif b.t == "hr" then
            return 1
        end
        return estimate_lines(b.text, 66)
    end
    local function split_words(s, cap)
        local pieces = {}
        local rest = s
        while #rest > cap do
            local cut = rest:sub(1, cap):match("^(.*)%s")
            if not cut or cut == "" then
                local j = cap
                while j > 1 and (rest:byte(j + 1) or 0) >= 0x80
                    and (rest:byte(j + 1) or 0) < 0xC0 do
                    j = j - 1
                end
                cut = rest:sub(1, j)
            end
            pieces[#pieces + 1] = cut
            rest = rest:sub(#cut + 1):match("^%s*(.*)$") or ""
        end
        if rest ~= "" then
            pieces[#pieces + 1] = rest
        end
        return pieces
    end
    local stream = {}
    for _, b in ipairs(blocks) do
        if (b.t == "p" or b.t == "li" or b.t == "num" or b.t == "q") and est_lines(b) > 7 then
            local pieces = split_words(b.text, 450)
            for pi, piece in ipairs(pieces) do
                if pi == 1 then
                    stream[#stream + 1] = { t = b.t, text = piece, level = b.level,
                                            marker = b.marker, loose = b.loose }
                elseif b.t == "li" or b.t == "num" then
                    stream[#stream + 1] = { t = "cont", text = piece }
                elseif b.t == "q" then
                    stream[#stream + 1] = { t = "q", text = piece }
                else
                    stream[#stream + 1] = { t = "contp", text = piece }
                end
            end
        elseif b.t == "code" and #split_lines(b.text) > 7 then
            local lines = split_lines(b.text)
            local i = 1
            while i <= #lines do
                local part = {}
                for j = i, math.min(i + 6, #lines) do
                    part[#part + 1] = lines[j]
                end
                stream[#stream + 1] = { t = "code", text = table.concat(part, "\n") }
                i = i + 7
            end
        else
            stream[#stream + 1] = b
        end
    end
    local function block_md(b)
        if b.t == "h" then
            return PTF_ON .. string.rep("#", b.level or 2) .. b.text .. PTF_OFF
        elseif b.t == "li" then
            return string.rep("  ", b.level or 0) .. "- " .. b.text
        elseif b.t == "num" then
            return string.rep("  ", b.level or 0) .. (b.marker or "1.") .. " " .. b.text
        elseif b.t == "q" then
            return "> " .. b.text
        elseif b.t == "hr" then
            return "---"
        elseif b.t == "code" then
            return "    " .. b.text:gsub("\n", "\n    ")
        elseif b.t == "cont" then
            return "    " .. b.text
        end
        return b.text
    end
    local function joiner(prev, cur)
        if cur.t == "cont" or cur.t == "contp" then
            return "\n"
        end
        if (prev.t == "li" or prev.t == "num") and (cur.t == "li" or cur.t == "num")
            and not cur.loose then
            return "\n"
        end
        if prev.t == "q" and cur.t == "q" then
            return "\n"
        end
        if prev.t == "code" and cur.t == "code" then
            return "\n"
        end
        return "\n\n"
    end
    local chunks = {}
    local parts = {}
    local cur_lines = 0
    local function flush()
        if #parts > 0 then
            local out = {}
            for i, pb in ipairs(parts) do
                if i > 1 then
                    out[#out + 1] = joiner(parts[i - 1], pb)
                end
                out[#out + 1] = block_md(pb)
            end
            chunks[#chunks + 1] = table.concat(out)
            parts = {}
            cur_lines = 0
        end
    end
    for _, b in ipairs(stream) do
        local bl = est_lines(b)
        if #parts > 0 and cur_lines + bl > 7 then
            flush()
        end
        parts[#parts + 1] = b
        cur_lines = cur_lines + bl
    end
    flush()
    if #chunks == 0 then
        chunks[1] = text or ""
    end
    return chunks
end

-- Flatten companion items/messages into renderable bubble/detail chunks.
-- Runs of detail items (commands, tools, file edits, thinking,
-- subagents) collapse into one tappable "Worked for Xs" header like
-- T3; expanding it inserts the step details inline. User prompts,
-- answers, questions, errors and plan (todo) rows stay visible.
local WORKED_KINDS = { command = true, tool = true, file = true, subagent = true }

local function iso_epoch(s)
    if type(s) ~= "string" then
        return nil
    end
    local y, mo, d, h, mi, se = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
    if not y then
        return nil
    end
    local ok, t = pcall(os.time, { year = tonumber(y), month = tonumber(mo),
                                  day = tonumber(d), hour = tonumber(h),
                                  min = tonumber(mi), sec = tonumber(se) })
    if ok then
        return t
    end
    return nil
end

local function fmt_worked_dur(secs)
    if not secs or secs < 2 then
        return nil
    end
    if secs < 60 then
        return secs .. "s"
    end
    if secs < 3600 then
        local m = math.floor(secs / 60)
        local s = secs - m * 60
        if s == 0 then
            return m .. "m"
        end
        return m .. "m " .. s .. "s"
    end
    local h = math.floor(secs / 3600)
    local m = math.floor((secs - h * 3600) / 60)
    return h .. "h " .. m .. "m"
end

local function build_descriptors(data, expanded)
    expanded = expanded or {}
    local descs = {}
    local function add_to(list, kind, text, max_chars, links)
        text = sanitize_text(text)
        local first = true
        -- Assistant replies chunk by markdown block (see
        -- assistant_chunks) so pages fill instead of breaking
        -- before tall coarse chunks; other kinds keep char splits.
        local chunks = (kind == "assistant") and assistant_chunks(text or "")
            or split_chunks(text or "", max_chars)
        for _, chunk in ipairs(chunks) do
            if chunk ~= "" or first then
                local d = { kind = kind, text = chunk, first = first }
                d.links = links
                list[#list + 1] = d
            end
            first = false
        end
    end
    local function add(kind, text, max_chars)
        add_to(descs, kind, text, max_chars)
    end
    local run_counter = 0
    local function item_failed(it0)
        if it0.status == "failed" or it0.status == "error" then
            return true
        end
        local t = it0.title and tostring(it0.title) or ""
        -- Server appends "(exit N)" only for nonzero exits; anchor
        -- the match so a command merely mentioning "(exit" in its
        -- own text does not break out as a false failure.
        return t:find("%(exit %d+%)$") ~= nil
    end
    -- mode: "live" (trailing run of a running thread), "stopped"
    -- (interrupted), or "done" (completed run before a barrier).
    local function emit_run(run_items, mode)
        if #run_items == 0 then
            return
        end
        run_counter = run_counter + 1
        local failed_items = {}
        local subs = 0
        local t0, t1 = nil, nil
        local wid = nil
        local first_start = nil
        for _, it0 in ipairs(run_items) do
            if not wid and it0.runId then
                wid = tostring((data.thread and data.thread.threadId) or "")
                    .. ":" .. tostring(it0.runId)
            end
            if not first_start and it0.startedAt then
                first_start = it0.startedAt
            end
            local a0 = iso_epoch(it0.startedAt)
            if a0 and (not t0 or a0 < t0) then
                t0 = a0
            end
            local b0 = iso_epoch(it0.completedAt)
            if b0 and (not t1 or b0 > t1) then
                t1 = b0
            end
            if it0.kind == "subagent" then
                subs = subs + 1
            end
            if item_failed(it0) then
                failed_items[#failed_items + 1] = it0
            end
        end
        -- Stable fold id so a manual expand/collapse survives
        -- live-tail rebuilds: runId (thread-scoped) preferred, else
        -- the first step's start time over ALL items (a step failing
        -- later must not orphan the persisted state).
        if not wid then
            wid = first_start or ("run" .. run_counter)
        end
        if mode == "live" then
            -- Keep "Working for Xs" ticking past the last completed
            -- step; the 1h guard keeps stale fixture/old timestamps
            -- from producing absurd durations.
            local now = os.time()
            if not t1 then
                t1 = now
            elseif now - t1 < 3600 then
                t1 = math.max(t1, now)
            end
        end
        -- Decide expansion BEFORE building step strings: collapsed
        -- runs never read their steps (failed steps break out below
        -- and rebuild themselves), so sanitizing/splitting every
        -- step of every collapsed run was pure waste on each build.
        -- Live runs stay COLLAPSED like T3 (user feedback 2026-12-17:
        -- auto-expanding printed every command line in full and
        -- flooded the screen; T3 shows "Running: ..." collapsed until
        -- tapped). Liveness is shown by the one-line "now" row below.
        local eff_expanded
        if expanded[wid] ~= nil then
            -- Stored preference wins (manual tap state persists across
            -- rebuilds). NOTE: a stored `false` (manually collapsed) is
            -- a real preference, distinct from "no preference": tests
            -- that collapse a fold then reopen must not treat the
            -- stored false as "toggle me on" on the next build.
            eff_expanded = expanded[wid] and true or false
        else
            eff_expanded = false
        end
        -- "Now" row for a collapsed live run: the latest step's title,
        -- truncated to ~90 chars so a long command never floods the
        -- page. Tappable (same target as the header) to expand.
        local now_desc = nil
        if mode == "live" and not eff_expanded and #run_items > 0 then
            local last_it = run_items[#run_items]
            local nt0 = tostring(last_it.title or "")
            if #nt0 > 90 then
                nt0 = nt0:sub(1, 90) .. "..."
            end
            if nt0 ~= "" then
                now_desc = { kind = "now", text = nt0, wid = wid }
            end
        end
        local steps = {}
        if eff_expanded then
            for _, it0 in ipairs(run_items) do
                local text = it0.title or ""
                if it0.detail and it0.detail ~= "" then
                    text = text .. "\n" .. it0.detail
                end
                if it0.status then
                    text = text .. " [" .. it0.status .. "]"
                end
                local before_n = #steps
                add_to(steps, it0.kind or "tool", text, 550)
                if it0.childThreadId then
                    for si2 = before_n + 1, #steps do
                        steps[si2].childThreadId = it0.childThreadId
                    end
                end
            end
        end
        local dur_txt = fmt_worked_dur((t0 and t1 and t1 > t0) and (t1 - t0) or nil)
        local title
        if mode == "live" then
            title = dur_txt and (_("Working for ") .. dur_txt) or _("Working...")
        elseif mode == "stopped" then
            title = dur_txt and (_("You stopped after ") .. dur_txt) or _("You stopped this response")
        elseif dur_txt then
            title = _("Worked for ") .. dur_txt
        else
            title = _("Worked")
        end
        title = title .. " · " .. #run_items .. ((#run_items == 1) and _(" step") or _(" steps"))
        if subs > 0 then
            title = title .. " · " .. subs .. ((subs == 1) and _(" subagent") or _(" subagents"))
        end
        title = title .. (eff_expanded and " v" or " >")
        descs[#descs + 1] = { kind = "worked", wid = wid, title = title,
                              steps = steps, expanded_effective = eff_expanded }
        if now_desc then
            descs[#descs + 1] = now_desc
        end
        if eff_expanded then
            for _, sd in ipairs(steps) do
                descs[#descs + 1] = sd
            end
        else
            -- Collapsed: failed steps break out and stay visible (T3
            -- keeps failures visible). Expanded: they are already in
            -- the steps in their original positions, no duplicates.
            for _, fit2 in ipairs(failed_items) do
                local ftext = fit2.title or ""
                if fit2.detail and fit2.detail ~= "" then
                    ftext = ftext .. "\n" .. fit2.detail
                end
                if fit2.status then
                    ftext = ftext .. " [" .. fit2.status .. "]"
                end
                local before_f = #descs
                add_to(descs, "error", ftext, 550)
                if fit2.childThreadId then
                    for si3 = before_f + 1, #descs do
                        descs[si3].childThreadId = fit2.childThreadId
                    end
                end
            end
        end
    end
    if data.items and #data.items > 0 then
        -- Work folds flush at visibility barriers (user prompts,
        -- approvals/questions, errors, todos, final answers) so
        -- chronology is preserved; assistant PREAMBLES are the one
        -- exception — T3 retains them above the pending fold — unless
        -- the pending work contains a failure the preamble refers to.
        -- Flushing at every assistant message (the original behavior)
        -- shattered one run into many folds and collapsed the live
        -- run mid-stream.
        --
        -- "Live" applies only to the LAST segment page: thread.running
        -- is global current state, and an older completed turn being
        -- read while a newer one runs must not render as live.
        local is_last_page = (not data.page) or (not data.pages) or (data.page >= data.pages)
        local thread_live = is_last_page and data.thread and data.thread.running
        local last_asst_idx, last_todo_idx = nil, nil
        for ii, it0 in ipairs(data.items) do
            if it0.kind == "assistant" then
                last_asst_idx = ii
            end
            if it0.kind == "todo" then
                last_todo_idx = ii
            end
        end
        local run = {}
        local function flush_run(mode)
            if #run > 0 then
                emit_run(run, mode or "done")
                run = {}
            end
        end
        local function run_has_failed()
            for _, it0 in ipairs(run) do
                if item_failed(it0) then
                    return true
                end
            end
            return false
        end
        local function vis_text(it0)
            local text = it0.title or it0.text or ""
            if it0.detail and it0.detail ~= "" then
                text = text .. "\n" .. it0.detail
            end
            if it0.status then
                text = text .. " [" .. it0.status .. "]"
            end
            return text
        end
        for ii, it in ipairs(data.items) do
            local kind = it.kind or "assistant"
            if WORKED_KINDS[kind] then
                run[#run + 1] = it
            elseif kind == "user" then
                flush_run("done")
                local utext = it.text or ""
                if it.inputIntent == "steer" or it.inputIntent == "promoted_queued_to_steer" then
                    utext = _("Steered:") .. "\n" .. utext
                elseif it.inputIntent == "queued_turn" then
                    utext = _("Queued:") .. "\n" .. utext
                end
                add("user", utext, 900)
            elseif kind == "assistant" then
                -- While this segment is live the last assistant text
                -- is a preamble, not the final answer (T3 only treats
                -- phase=final_answer as terminal); keeping it out of
                -- the final slot is what lets the live run expand.
                if it.phase == "final_answer"
                    or (ii == last_asst_idx and not thread_live) then
                    local fmode = "done"
                    if is_last_page and data.thread and data.thread.status == "interrupted"
                        and ii == last_asst_idx then
                        fmode = "stopped"
                    end
                    flush_run(fmode)
                    add_to(descs, "assistant", it.text or "", 650, it.links)
                else
                    if run_has_failed() then
                        flush_run("done")
                    end
                    add_to(descs, "assistant", it.text or "", 650, it.links)
                end
            elseif kind == "todo" then
                -- Superseded plans collapse to the latest one only.
                if ii == last_todo_idx then
                    flush_run("done")
                    add("todo", vis_text(it), 550)
                end
            elseif kind == "approval" or kind == "question" then
                flush_run("done")
                descs[#descs + 1] = { kind = kind, text = vis_text(it), first = true,
                                      requestId = it.requestId }
            else
                flush_run("done")
                add(kind, vis_text(it), 550)
            end
        end
        local tail_mode = "done"
        if thread_live then
            tail_mode = "live"
        elseif is_last_page and data.thread and data.thread.status == "interrupted" then
            tail_mode = "stopped"
        end
        flush_run(tail_mode)
    else
        for _, m in ipairs(data.messages or {}) do
            if (m.role or "") == "user" then
                add("user", m.text or "", 450)
            else
                add("assistant", m.text or "", 650)
            end
        end
    end
    return descs
end

-- User bubbles hug their text (like T3 chat), capped at 74% of the width.
-- Width comes from measured glyphs when available (char-count estimates
-- mis-size narrow/wide/UTF-8 text badly); byte-count math is the fallback.
local _bw_cache = {}
local _bw_n = 0
local function bubble_width_for(text, content_w)
    -- Memoized: partition, make_block and render fallbacks all probe
    -- the same user text per render (3 passes); glyph measurement is
    -- the expensive part and the answer never changes for a text.
    local cache_key = content_w .. "|" .. text
    local cached_w = _bw_cache[cache_key]
    if cached_w then
        return cached_w
    end
    local maxw = math.floor(content_w * 0.74)
    local w = 0
    local ok = pcall(function()
        local face = Font:getFace("cfont", BODY_SIZE)
        for _, line in ipairs(split_lines(text)) do
            if line ~= "" then
                local tw = TextWidget:new{ text = line, face = face }
                local sz = tw:getSize()
                if sz and sz.w and sz.w > w then
                    w = sz.w
                end
            end
        end
    end)
    if not ok or w <= 0 then
        local longest = 0
        for _, line in ipairs(split_lines(text)) do
            if #line > longest then
                longest = #line
            end
        end
        w = longest * 16
    end
    w = w + 48
    if w > maxw then
        w = maxw
    end
    if w < 240 then
        w = 240
    end
    if _bw_cache[cache_key] == nil then
        -- Cap 1024 (R18, retention only): wipe-all at 256 caused
        -- re-measure bursts on long threads; values are pure.
        if _bw_n > 1024 then
            _bw_cache = {}
            _bw_n = 0
        end
        _bw_cache[cache_key] = w
        _bw_n = _bw_n + 1
    end
    return w
end

-- Measured-height cache (thread view): TextBoxWidget:getSize() forces
-- a full text layout, and the same blocks are re-measured on every
-- swipe/render/partition. Keys are branch-aware (see mh_key in
-- showThread); values are the exact heights make_block/render use.
-- Module-level so it survives the per-open closures. Cleared when
-- the screen dims change (rotation/font-scale epochs bake into keys
-- only via content_w, so a dims change must flush).
local _mh_cache = {}
local _mh_n = 0
local _mh_dims = ""
local function _mh_check_dims()
    local dims = layout_key()
    if dims ~= _mh_dims then
        _mh_dims = dims
        _mh_cache = {}
        _mh_n = 0
        _bw_cache, _bw_n = {}, 0
        _flow_wcache, _flow_wcache_n = {}, 0
    end
end
local function _mh_get(key)
    return _mh_cache[key]
end
local function _mh_put(key, val)
    if _mh_cache[key] == nil then
        _mh_n = _mh_n + 1
        -- Cap 1024 (R18, retention only): wipe-all at 256 caused
        -- re-measure bursts on long threads; values are pure.
        if _mh_n > 1024 then
            _mh_cache = {}
            _mh_n = 1
        end
    end
    _mh_cache[key] = val
end

-- Fallback heights only (used when a widget cannot report its size).
-- Factors calibrated on device: effective line height ~46px at face
-- 18 and ~19px average char width (under-counting either overflows
-- the page and pushes the button row off-screen, seen 2026-12-16).
-- Line counts use the glyph-weighted estimator (R11) so wide/narrow
-- letter mixes fill pages tighter. User prefers the print/sans face:
-- body stays cfont 18 (serif experiment reverted 2026-12-17).
-- R20 cleanup: ONE block-geometry table read by both the partition
-- estimator (desc_height) and make_block's flow widths. Was three
-- independently-priced copies (desc_height / mh_key_compute /
-- make_block) that drifted — the button-off-screen bug class.
-- px_per_char: divisor for chars-per-line at each block type.
-- line_h: pixels per wrapped line. mono_ch: chars/line in code.
local BLOCK_GEO = {
    body_px = 46,      -- 18pt body line height (est)
    quote_px = 42,     -- 16pt quote line height
    code_px = 40,      -- 15pt mono line height
    li_indent = 30,    -- bullet column width
    num_indent = 20,   -- numbered column base
    num_char = 11,     -- per marker char
    level_indent = 26, -- per nesting level
    quote_indent = 22, -- blockquote bar + padding
    quote_div = 17,    -- chars divisor inside quote
    code_ch = 132,     -- mono chars per line
    hr_px = 4,
    body_div = 19,     -- chars divisor for body/li/num at 18pt
    head_div = 0.95,   -- heading width divisor factor
    head_mult = 2.4,   -- heading line-height multiplier
}

local function desc_height(d, content_w)
    if d.kind == "worked" then
        return 40
    elseif d.kind == "user" then
        local bw = bubble_width_for(d.text, content_w or 1212)
        local cpl = math.max(18, math.floor((bw - 24) / 19))
        -- R13c: bubbles split heading lines into sized textboxes
        -- (taller than 18pt lines) — price them so partitioning
        -- does not overflow the subpage (device-verified).
        local h = 28
        local any_h = false
        for _, ln in ipairs(split_lines(d.text)) do
            local hashes = ln:match("^\239\191\178(#+)")
            if not hashes then
                hashes = ln:match("^%s*(#+)%s+")
            end
            if hashes then
                any_h = true
                local hl = math.min(6, #hashes)
                h = h + heading_size(hl) * 2.6
            else
                h = h + estimate_wlines(ln, cpl) * 46
            end
        end
        if not any_h then
            return estimate_wlines(d.text, cpl) * 46 + 28
        end
        return h
    elseif d.kind == "assistant" then
        -- Block-aware estimate: list/quote text runs narrower than the
        -- full measure, headings are larger, gaps sit between blocks.
        -- Blocks memoize on the descriptor (same table make_block uses),
        -- so partition + render share one parse per desc (hill-climb R2:
        -- re-parsing every desc on every partition was a top render cost).
        local w = content_w or 1212
        local h = 12
        local prev = nil
        d._blocks = d._blocks or parse_md_blocks(d.text)
        for _, b in ipairs(d._blocks) do
            h = h + md_block_gap(prev, b)
            if b.t == "h" then
                local hs = heading_size(b.level)
                h = h + estimate_wlines(b.text, math.max(18, math.floor(w / (hs * BLOCK_GEO.head_div)))) * (hs * BLOCK_GEO.head_mult)
            elseif b.t == "li" then
                local tw = math.max(80, w - BLOCK_GEO.li_indent - (b.level or 0) * BLOCK_GEO.level_indent)
                h = h + estimate_wlines(b.text, math.max(18, math.floor(tw / BLOCK_GEO.body_div))) * BLOCK_GEO.body_px
            elseif b.t == "num" then
                local tw = math.max(80, w - BLOCK_GEO.num_indent - #tostring(b.marker or "") * BLOCK_GEO.num_char - (b.level or 0) * BLOCK_GEO.level_indent)
                h = h + estimate_wlines(b.text, math.max(18, math.floor(tw / BLOCK_GEO.body_div))) * BLOCK_GEO.body_px
            elseif b.t == "q" then
                h = h + estimate_wlines(b.text, math.max(18, math.floor((w - BLOCK_GEO.quote_indent) / BLOCK_GEO.quote_div))) * BLOCK_GEO.quote_px
            elseif b.t == "code" then
                -- Mono face at 15pt: ~9px/char -> ~134 chars/line.
                h = h + estimate_wlines(b.text, BLOCK_GEO.code_ch) * BLOCK_GEO.code_px
            elseif b.t == "hr" then
                h = h + BLOCK_GEO.hr_px
            else
                h = h + estimate_wlines(b.text, math.max(18, math.floor(w / BLOCK_GEO.body_div))) * BLOCK_GEO.body_px
            end
            prev = b
        end
        return h
    end
    return estimate_wlines(d.text, 88) * 36 + 12
end

-- Tappable sidebar row (TouchMenuItem pattern): tap zone = own dimen,
-- onTapSelect fires the stored onTap callback.
local SidebarRow = InputContainer:extend{
    onTap = nil,
}

function SidebarRow:init()
    self.ges_events = {
        TapSelect = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
        HoldSelect = {
            GestureRange:new{
                ges = "hold",
                range = self.dimen,
            },
        },
        SwipeSelect = {
            GestureRange:new{
                ges = "swipe",
                range = self.dimen,
            },
        },
    }
end

function SidebarRow:onTapSelect(arg, ges)
    if self.actionWidth and ges and ges.pos and ges.pos.x >= self.dimen.x + self.dimen.w - self.actionWidth then
        self.onHold()
    elseif self.onTap then
        self.onTap()
    end
    return true
end

function SidebarRow:onHoldSelect(arg, ges)
    if self.onHold then
        self.onHold()
    end
    return true
end

function SidebarRow:onSwipeSelect(arg, ges)
    if self.onSwipe then
        return self.onSwipe(ges) and true or false
    end
    return false
end

function AgentCompanion:_loadConnection(connection)
    -- Extra plugin directories need not share a parent with KOReader's
    -- writable data directory. Older builds use the standard sibling path.
    local has_storage, storage = pcall(require, "datastorage")
    local settings = has_storage and storage.getSettingsDir and storage:getSettingsDir()
        or self.path .. "/../../settings"
    self._settingsDir = settings .. "/agentcompanion/"
    BASE_URLS = {}
    _good_base = nil
    self._configError = nil
    _proxy = nil
    _proxy_bases = nil
    self._proxyCfg = nil
    local ok, cfg = true, connection
    if not connection then
        ok, cfg = pcall(dofile, self.path .. "/config.lua")
        self._machines = ok and type(cfg) == "table" and cfg.machines or nil
    end
    if not ok then
        -- Broken config.lua: say so instead of silently using defaults.
        self._configError = "Cannot read config.lua. Check its location and syntax."
    elseif type(cfg) == "table" then
        local function clean_url(u)
            if type(u) ~= "string" then
                return nil
            end
            u = u:match("^%s*(.-)%s*$") or ""
            u = u:gsub("/+$", "")
            if u == "" then
                return nil
            end
            if u:sub(1, 7) ~= "http://" and u:sub(1, 8) ~= "https://" then
                return nil
            end
            return u
        end
        self._skills = cfg.skills
        local proxy_url = clean_url(cfg.proxy)
        local base_url = clean_url(cfg.base_url)
        if proxy_url and not base_url then
            -- Proxy without a tailnet base would route LAN addresses
            -- through the proxy; ignore it and flag the misconfig.
            self._configError = "proxy set without base_url; proxy ignored"
            proxy_url = nil
        end
        if proxy_url then
            _proxy = proxy_url
            self._proxyCfg = proxy_url
        end
        if base_url then
            BASE_URLS[1] = base_url
            if _proxy then _proxy_bases = { base_url } end
        end
        if type(cfg.fallback_urls) == "table" then
            for _, url in ipairs(cfg.fallback_urls) do
                local fallback = clean_url(url)
                if fallback and fallback ~= base_url then BASE_URLS[#BASE_URLS + 1] = fallback end
            end
        end
    end
    for _, url in ipairs(FALLBACK_BASES) do
        if url ~= BASE_URLS[1] then BASE_URLS[#BASE_URLS + 1] = url end
    end
    local identity = BASE_URLS[1] or ""
    if ok and type(cfg) == "table" and type(cfg.profile) == "string" then
        identity = identity .. "\n" .. cfg.profile
    end
    local prefix = storage_prefix(identity)
    if self._storagePrefix and self._storagePrefix ~= prefix then
        self._groupToggles = nil
        self._sidebarData, self._sidebarHash, self._sidebarEntries = nil, nil, nil
        self._modelsCache, self._usageDataCache, self._threadDataCache = nil, nil, nil
        self._usageDiskTried, self._sidebarDiskTried = nil, nil
        self._sidebarDiskSeq, self._sidebarDiskAt = nil, nil
        self._threadFp, self._threadFpTid, self._threadLiveVersion = nil, nil, nil
        self._searchQuery, self._sidebarPage, self._searchResults = nil, 1, nil
        self._syncGen = (self._syncGen or 0) + 1
        self._threadSyncGen = (self._threadSyncGen or 0) + 1
    end
    self._storagePrefix = prefix
end

function AgentCompanion:init()
    self:_loadConnection()
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()

end

-- Shared by the live sidebar, usage, limits and the offline gallery.
local function providerImage(self, key, size)
    key = tostring(key or "")
    if not key:match("^[%w_%-]+$") then key = "generic" end
    local path = self.path .. "/icons/" .. key .. ".png"
    local missing = not icon_exists(path)
    if missing then path = self.path .. "/icons/generic.png" end
    return ImageWidget:new{ file = path, width = size, height = size }, missing
end

function AgentCompanion:showProviderIcons()
    local file = io.open(self.path .. "/icons/providers.tsv", "r")
    if not file then return show_error(_("Missing icons/providers.tsv")) end
    local entries = {}
    for line in file:lines() do
        local key, name = line:match("^([%w_%-]+)\t([^\r\n]+)")
        if key then entries[#entries + 1] = { key = key, name = name } end
    end
    file:close()
    if #entries == 0 then return show_error(_("Empty provider list")) end

    local w, h = Screen:getWidth(), Screen:getHeight()
    local width = w - 48
    local dialog
    local function close()
        if dialog then UIManager:close(dialog, "full") end
        dialog = nil
    end
    local function render(page)
        local title = tb(_("Provider icons"), 22, width)
        local buttons = ButtonTable:new{ width = width, buttons = { {
            { text = _("Previous"), callback = function() render(page - 1) end },
            { text = _("Close"), callback = close },
            { text = _("Next"), callback = function() render(page + 1) end },
        } } }
        local info = tb("1 / 1", 15, width)
        local available = h - 72 - measured_h(title, 64) - measured_h(info, 48) - measured_h(buttons, 96)
        local row_h = math.max(92, measured_h(title, 64) + 16)
        local count = math.max(1, math.floor(available / row_h))
        local pages = math.ceil(#entries / count)
        -- Balance the last page and keep both icon columns aligned.
        count = math.ceil(#entries / pages)
        row_h = math.floor(available / count)
        page = (page - 1) % pages + 1
        local widgets = { align = "left", title,
            tb(string.format(_("Page %d of %d   /   36 px and 72 px"), page, pages), 15, width),
            VerticalSpan:new{ width = 12 } }
        local start = (page - 1) * count + 1
        local used = 0
        for i = start, math.min(start + count - 1, #entries) do
            local e = entries[i]
            local small, missing = providerImage(self, e.key, 36)
            local large = providerImage(self, e.key, 72)
            local label = (e.key:match("^acp%-") and "ACP / " or "") .. e.name
            if missing then label = label .. _(" (missing)") end
            local row = HorizontalGroup:new{
                small, HorizontalSpan:new{ width = 24 }, large, HorizontalSpan:new{ width = 24 },
                TextWidget:new{ text = label, face = Font:getFace("cfont", 16), max_width = width - 156 },
            }
            widgets[#widgets + 1] = row
            widgets[#widgets + 1] = VerticalSpan:new{ width = math.max(0, row_h - measured_h(row, 72)) }
            used = used + row_h
        end
        widgets[#widgets + 1] = VerticalSpan:new{ width = math.max(0, available - used) }
        widgets[#widgets + 1] = buttons
        close()
        dialog = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE, bordersize = 0, padding = 24,
            margin = 0, radius = 0, width = w, height = h, covers_fullscreen = true,
            VerticalGroup:new(widgets),
        }
        UIManager:show(dialog, "full")
    end
    render(1)
end

function AgentCompanion:_closeMachineView()
    if not self then return end
    self._syncGen = (self._syncGen or 0) + 1
    self._threadSyncGen = (self._threadSyncGen or 0) + 1
    local function drop(widget)
        if widget and self:_inStack(widget) then
            UIManager:close(widget)
        end
    end
    drop(self._lastThreadWidget)
    drop(self._lastThreadWidgetClosed)
    drop(self._sidebarWidget)
    drop(self._usageWidget)
    self._lastThreadWidget = nil
    self._lastThreadWidgetClosed = nil
    self._lastThreadWidgetClosedTid = nil
    self._sidebarWidget = nil
    self._usageWidget = nil
end

function AgentCompanion:_isMachineHub()
    return type(self._machines) == "table" and #self._machines > 0 and not self._ownerAgent
end

function AgentCompanion:_validMachines()
    local machines = self._machines
    if type(machines) ~= "table" or #machines == 0 then return nil end
    local names = {}
    for _, machine in ipairs(machines) do
        if type(machine) ~= "table" or type(machine.name) ~= "string"
            or not machine.name:match("%S") or names[machine.name]
            or type(machine.base_url) ~= "string"
            or not machine.base_url:match("^http://[^/%s]+/[%w%._~%-]+/?$")
            or machine.fallback_urls ~= nil
            or (machine.proxy ~= nil and (type(machine.proxy) ~= "string"
                or not machine.proxy:match("^http://127%.0%.0%.1:%d+$"))) then
            return nil
        end
        names[machine.name] = true
    end
    return machines
end

function AgentCompanion:fetchJson(method, path, body, timeout_sec)
    return http_json(method, path, body, timeout_sec)
end

function AgentCompanion:postActionNote(tid, body, on_ok, timeout_sec)
    return post_note(tid, body, on_ok, timeout_sec)
end

function AgentCompanion:_machineSession(index)
    local machines = self._machines
    local entry = machines and machines[index]
    if not entry then return nil end
    self._machineSessions = self._machineSessions or {}
    local session = self._machineSessions[index]
    if not session or session._machineEntry ~= entry then
        session = newSession()
        session.path, session.ui = self.path, self.ui
        session._machines = machines
        session._ownerAgent = self
        session._machineIndex = index
        session._machineName = entry.name
        session._machineEntry = entry
        self._machineSessions[index] = session
    end
    session:_loadConnection(entry)
    return session
end

function AgentCompanion:_fetchAllThreads()
    local merged = { threads = {}, waiting = {}, archived = {}, _waitingByMachine = {}, seqParts = {} }
    local errors, any_ok = {}, false
    for index, entry in ipairs(self._machines or {}) do
        local child = self:_machineSession(index)
        local version, reachable, err = child:_syncFetch(8)
        local data
        if reachable or version then
            data, err = child:fetchJson("GET", "/api/threads", nil, 95)
        end
        if data then
            any_ok = true
            for rank, t in ipairs(data.threads or {}) do
                t._machineName = entry.name
                t._machineIndex = index
                t._machineOrder = rank
                merged.threads[#merged.threads + 1] = t
            end
            local wlist = {}
            for _, w in ipairs(data.waiting or {}) do
                w._machineName = entry.name
                w._machineIndex = index
                wlist[#wlist + 1] = w
                merged.waiting[#merged.waiting + 1] = w
            end
            merged._waitingByMachine[index] = wlist
            for rank, a in ipairs(data.archived or {}) do
                a._machineName = entry.name
                a._machineIndex = index
                a._machineOrder = rank
                merged.archived[#merged.archived + 1] = a
            end
            local seqv = data.seq
            if seqv == nil or seqv == "" then seqv = version end
            merged.seqParts[#merged.seqParts + 1] = entry.name .. "=" .. tostring(seqv or "")
        else
            if not reachable and not version then
                errors[#errors + 1] = entry.name .. ": " .. tostring(err or "unreachable")
            end
            merged.seqParts[#merged.seqParts + 1] = entry.name .. "="
        end
    end
    if not any_ok then
        return nil, table.concat(errors, "; ")
    end
    merged.seq = table.concat(merged.seqParts, "|")
    return merged
end

function AgentCompanion:openMachine(from_view)
    if self._ownerAgent then return self._ownerAgent:openMachine(from_view) end
    local machines = self._machines
    if machines == nil then return self:showThreads(nil, nil, true) end
    if not from_view then
        self._machineFilter = nil
        return self:showThreads(nil, nil, true)
    end
    if not self:_validMachines() then
        show_error(_("Check machines in config.lua. Each needs a unique name and a companion URL with its own token."))
        return
    end
    local menu
    local items = {}
    local active = self._activeThreadSession
    local function pick(index)
        UIManager:close(menu)
        if active then
            active:_closeMachineView()
            self._activeThreadSession = nil
        end
        self._machineFilter = index
        close_note()
        self:showThreads(nil, nil, true)
    end
    if #machines > 1 or self._machineFilter ~= nil then
        items[#items + 1] = { text = _("All machines"), callback = function() pick(nil) end }
    end
    for index, entry in ipairs(machines) do
        items[#items + 1] = { text = entry.name, callback = function() pick(index) end }
    end
    items[#items + 1] = { text = _("Cancel"), callback = function() UIManager:close(menu) end }
    menu = Menu:new{ title = _("Choose machine"), item_table = items,
        width = Screen:getWidth(), height = Screen:getHeight() }
    UIManager:show(menu, "full")
end

function AgentCompanion:addToMainMenu(menu_items)
    menu_items.kindle_agent_gestures = {
        text = _("T3 Kindle - Gestures"),
        sorting_hint = "tools",
        callback = function()
            UIManager:scheduleIn(0.3, function()
                UIManager:show(InfoMessage:new{
                    text = _("Thread list\nSwipe left on a thread for Settle, Snooze or Archive. Swipe right to hide. Hold for more.\n\nOpen thread\nSwipe left or tap the right edge for the next page. Swipe right or tap the left edge to go back a page."),
                })
            end)
        end,
    }
    menu_items.kindle_agent_icons = {
        text = _("T3 Kindle - Provider icons"),
        sorting_hint = "tools",
        callback = function()
            UIManager:scheduleIn(0.3, function() self:showProviderIcons() end)
        end,
    }
    menu_items.kindle_agent = {
        text = _("T3 Kindle"),
        -- Main Tools list, not the buried More tools sub-tab
        sorting_hint = "tools",
        callback = function()
            -- Deferred so the parent menu finishes closing before we open ours
            -- (avoids the opening tap carrying through and dismissing the new screen).
            UIManager:scheduleIn(0.3, function()
                self:openMachine()
            end)
        end,
    }
end

-- Wake from sleep: Wi-Fi re-associates and timers fire late; invalidate
-- the remembered base and restart a poll that may have died at its cap.
function AgentCompanion:onResume()
    if self._activeMachine then return self._activeMachine:onResume() end
    _good_base = nil
    self._syncIdle = 0
    self._syncOfflineNotified = false
    self._offlineRendered = false
    if self._sidebarWidget and self:_inStack(self._sidebarWidget) then
        self._syncGen = (self._syncGen or 0) + 1
        self:_scheduleSidebarPoll(self._syncGen, 0)
    end
    -- Revive a thread live-tail that died at its failure cap while
    -- the device slept (Wi-Fi drops in sleep, polls burn retries).
    -- R19 QA: bump the thread generation FIRST, exactly like the
    -- sidebar path above. Without it, every wake spawned a second
    -- poll chain racing the first (double /live GETs, double renders).
    if self._threadPollRestart and self._lastThreadWidget
        and self:_inStack(self._lastThreadWidget) then
        self._threadSyncGen = (self._threadSyncGen or 0) + 1
        self._threadPollRestart()
    end
end

function AgentCompanion:onKindleAgentOpen()
    UIManager:scheduleIn(0.3, function()
        self:openMachine()
    end)
    return true
end

function AgentCompanion:onDispatcherRegisterActions()
    -- Gesture / Quick Action assignable (KOReader dispatcher)
    Dispatcher:registerAction("kindle_agent_open", {
        category = "none",
        event = "KindleAgentOpen",
        title = _("T3 Kindle: open threads"),
        general = true,
    })
    -- SimpleUI Quick Action registry (external plugin API), so it can be
    -- placed on the home screen's Quick Actions row / bottom bar.
    -- This plugin loads before SimpleUI alphabetically, so SimpleUI's module
    -- path may not be registered yet; add it ourselves as a fallback.
    local ok_qa, QA = pcall(require, "features/sui_quickactions")
    if not ok_qa and self.path then
        local original = package.path
        package.path = original .. ";" .. self.path .. "/../simpleui.koplugin/?.lua"
        ok_qa, QA = pcall(require, "features/sui_quickactions")
        package.path = original
    end
    logger.warn("agentcompanion: SimpleUI QA require ok=", ok_qa, "err=", ok_qa and "" or tostring(QA))
    if ok_qa and QA and QA.register then
        local ok_reg, rerr = pcall(function()
            QA.register({
                id = "kindle_agent_open",
                label = _("T3 Kindle"),
                icon = "nerd:EB30",
                kind = "dialog",
                execute = function(ctx)
                    UIManager:scheduleIn(0.3, function()
                        self:openMachine()
                    end)
                end,
            })
        end)
        logger.warn("agentcompanion: SimpleUI QA register ok=", ok_reg, "err=", ok_reg and "" or tostring(rerr))
    end
end

function AgentCompanion:_atLog(msg)
    self._atLogN = (self._atLogN or 0) + 1
    if self._atLogN > (self._atUidump and 3000 or 300) then
        return
    end
    local p = self._settingsDir .. "autotest-result.txt"
    local f = io.open(p, "a")
    if f then
        f:write(tostring(msg) .. "\n")
        f:close()
    end
end

function AgentCompanion:_topWidget()
    local st = UIManager._window_stack
    if st and #st > 0 then
        return st[#st].widget
    end
    return nil
end

-- True when the widget is still on the window stack. A missing stack
-- (test stubs) counts as present so poll loops behave as on device.
function AgentCompanion:_inStack(widget)
    local st = UIManager._window_stack
    if not st then
        return widget ~= nil
    end
    if not widget then
        return false
    end
    for i = 1, #st do
        if st[i].widget == widget then
            return true
        end
    end
    return false
end

function AgentCompanion:_stackDesc()
    local st = UIManager._window_stack
    if not st then
        return "nostack"
    end
    local parts = { "depth=" .. #st }
    for i, win in ipairs(st) do
        local w = win.widget
        local label = tostring(w and w.name or w)
        parts[#parts + 1] = i .. ":" .. label
    end
    return table.concat(parts, " ")
end

function AgentCompanion:_countTextBoxes(widget, visited, acc)
    if type(widget) ~= "table" then
        return 0
    end
    visited = visited or {}
    acc = acc or { n = 0 }
    if visited[widget] then
        return acc.n
    end
    visited[widget] = true
    if type(widget.text) == "string" and type(widget.getTextHeight) == "function" then
        acc.n = acc.n + 1
    end
    for _, v in pairs(widget) do
        if type(v) == "table" then
            self:_countTextBoxes(v, visited, acc)
        end
    end
    return acc.n
end

function AgentCompanion:_findButton(widget, text, visited)
    if type(widget) ~= "table" then
        return nil
    end
    visited = visited or {}
    if visited[widget] then
        return nil
    end
    visited[widget] = true
    if widget.buttonLabel == text and type(widget.onTap) == "function" then
        return { text = text, callback = function() widget.onTap() end }
    end
    if type(widget.buttons) == "table" then
        for _, row in ipairs(widget.buttons) do
            if type(row) == "table" then
                for _, b in ipairs(row) do
                    if type(b) == "table" and b.text == text then
                        return b
                    end
                end
            end
        end
    end
    for _, v in pairs(widget) do
        if type(v) == "table" then
            local found = self:_findButton(v, text, visited)
            if found then
                return found
            end
        end
    end
    return nil
end

-- Structured widget-tree dump for tests/ui_compare.py: one DUMP line
-- per node (pre-order). Text is byte-sanitized (non-ASCII as <XX>) so
-- the result file survives any locale decoding on the PC side.
function AgentCompanion:_uidumpLines(root)
    local lines = {}
    local state = { n = 0 }
    local function clean(s, maxb)
        s = tostring(s or ""):gsub("|", "/"):gsub("\n", " "):gsub("\r", " ")
        if #s > maxb then
            local j = maxb
            while j > 1 and (s:byte(j + 1) or 0) >= 0x80 and (s:byte(j + 1) or 0) < 0xC0 do
                j = j - 1
            end
            s = s:sub(1, j)
        end
        return (s:gsub(".", function(c)
            local b = c:byte()
            if b < 32 or b > 126 then
                return string.format("<%02X>", b)
            end
            return c
        end))
    end
    -- Device widgets carry no .name; identify the class by metatable
    -- identity against the widget classes required at the top.
    local function class_name(w)
        if w._class_name then
            return w._class_name
        end
        local mt = getmetatable(w)
        local cls = mt and mt.__index
        if cls == VerticalGroup then return "VerticalGroup" end
        if cls == HorizontalGroup then return "HorizontalGroup" end
        if cls == VerticalSpan then return "VerticalSpan" end
        if cls == HorizontalSpan then return "HorizontalSpan" end
        if cls == FrameContainer then return "FrameContainer" end
        if cls == InputContainer then return "InputContainer" end
        if cls == LineWidget then return "LineWidget" end
        if cls == TextBoxWidget then return "TextBoxWidget" end
        if cls == ButtonTable then return "ButtonTable" end
        if cls == ImageWidget then return "ImageWidget" end
        return w.name or "?"
    end
    local function walk(w, depth)
        state.n = state.n + 1
        if state.n > 1200 or depth > 16 or type(w) ~= "table" then
            return
        end
        local name = class_name(w)
        if type(w.text) == "string" and w.face and w.width then
            local fs = "?"
            pcall(function()
                fs = tostring(w.face.size or w.face[1] or w.face[2] or "?")
            end)
            lines[#lines + 1] = string.format("DUMP|%d|TB|size=%s|w=%s|al=%s|t=%s",
                depth, fs, tostring(w.width), tostring(w.alignment or "left"), clean(w.text, 160))
            return
        end
        -- Never compare a blitbuffer field to nil: its __eq metamethod
        -- crashes on a nil operand (seen on device 2026-12-16). Test
        -- key presence via pairs instead.
        local has_bg = false
        if name ~= "LineWidget" then
            for k in pairs(w) do
                if k == "background" then
                    has_bg = true
                    break
                end
            end
        end
        if name == "LineWidget" or (w.dimen and has_bg and type(w[1]) ~= "table") then
            lines[#lines + 1] = string.format("DUMP|%d|LINE|w=%s|h=%s",
                depth, tostring(w.dimen.w or "?"), tostring(w.dimen.h or "?"))
            return
        end
        if type(w.buttons) == "table" then
            local parts = {}
            for _, row in ipairs(w.buttons) do
                if type(row) == "table" then
                    for _, cell in ipairs(row) do
                        if type(cell) == "table" and cell.text then
                            parts[#parts + 1] = tostring(cell.text)
                        end
                    end
                end
            end
            lines[#lines + 1] = string.format("DUMP|%d|BTN|t=%s",
                depth, clean(table.concat(parts, ","), 90))
            return
        end
        local has_children = type(w[1]) == "table"
        if not has_children and type(w.width) == "number" then
            local dir = (name == "VerticalSpan" and "V") or (name == "HorizontalSpan" and "H") or "?"
            lines[#lines + 1] = string.format("DUMP|%d|SPAN|dir=%s|w=%s",
                depth, dir, tostring(w.width))
            return
        end
        lines[#lines + 1] = string.format("DUMP|%d|GRP|name=%s", depth, clean(name, 24))
        if has_children then
            local i = 1
            while type(w[i]) == "table" do
                walk(w[i], depth + 1)
                i = i + 1
                if i > 64 then break end
            end
        end
    end
    walk(root, 0)
    return lines
end

function AgentCompanion:runAutotest(at)
    self:_atLog("start action=" .. tostring(at.action))
    if (at.action == "thread" or at.action == "threadclose" or at.action == "send"
        or at.action == "lagprobe") and (not at.threadId or at.threadId == "") then
        self:_atLog("Explicit test thread required")
        return
    end
    if at.profile then
        self._atProfile = true
    end
    -- R10 sidebar profile hooks (autotest only): same clock pattern
    -- as thread prof. _sbProfNow is nil unless profiling.
    if self._atProfile then
        local _srok, _srot = pcall(require, "socket")
        self._sbProfNow = (_srok and _srot and _srot.gettime) or os.clock
    end
    if at.action == "modeloptions" then
        -- Preview live descriptors without a thread ID, start or configure request.
        local ok, err = pcall(function()
            local catalog = assert(http_json("GET", "/api/models", nil, 30))
            local model
            for _, candidate in ipairs(catalog.models or {}) do
                if candidate.model == at.text then model = candidate break end
            end
            assert(model and #model.optionDescriptors > 0, "model has no options")
            local captured
            local function preview()
                self:showModelOptions(model, nil, function(options) captured = options end,
                    function() end, false)
            end
            preview()
            local function choose(index)
                local item = assert(self:_topWidget().item_table[index])
                item.callback()
            end
            for i, desc in ipairs(model.optionDescriptors) do
                choose(i)
                -- Default is the first row, Back the last. Pick the last concrete value.
                choose(#self:_topWidget().item_table - 1)
            end
            choose(#model.optionDescriptors + 1)
            assert(captured and #captured == #model.optionDescriptors, "option count")
            for i, d in ipairs(model.optionDescriptors) do
                assert(captured[i].id == d.id, "option id")
                if d.type == "select" then
                    assert(captured[i].value == d.options[#d.options].id, "choice")
                else
                    assert(captured[i].value == false, "boolean off")
                end
            end
            -- Leave the first list visible for the driver screenshot.
            preview()
            choose(1)
        end)
        self:_atLog("optionsprobe ok=" .. tostring(ok) .. " " .. tostring(err or ""))
        self:_atLog("done")
    elseif at.action == "icons" then
        self:showProviderIcons()
        self:_atLog("icons-shown " .. self:_stackDesc())
        self:_atLog("done")
    elseif at.action == "search" then
        self._sidebarPage = 2
        self:showThreads()
        UIManager:scheduleIn(1, function()
            local ok, err = pcall(function()
                local sidebar = assert(self._sidebarWidget)
                local tap = assert(self:_findButton(sidebar, _("Search threads"))).callback
                local function open()
                    tap()
                    assert(self:_inStack(sidebar) and self._sidebarPage == 2, "lost page")
                    for _, win in ipairs(UIManager._window_stack) do
                        if win.widget.getFields then return win.widget end
                    end
                    error("no dialog")
                end
                local dialog = open()
                dialog.buttons[1][1].callback()
                assert(self:_topWidget() == sidebar and self._sidebarPage == 2, "cancel")
                open():onCloseDialog()
                assert(self:_topWidget() == sidebar and self._sidebarPage == 2, "back")
                dialog = open()
                dialog.input_fields[1]:setText(at.text)
                dialog.buttons[1][3].callback()
                assert(self._searchQuery == at.text and self._sidebarPage == 1, "submit")
                local found = false
                for _, entry in ipairs(self._sidebarEntries) do
                    if entry.kind == "thread" then found = true end
                end
                assert(found and self._sidebarWidget ~= sidebar, "results")
            end)
            self:_atLog("searchprobe ok=" .. tostring(ok) .. " " .. tostring(err or ""))
            self:_atLog("done")
        end)
    elseif at.action == "list" then
        self:showThreads()
        self:_atLog("list-shown " .. self:_stackDesc())
        self:_atLog("done")
    elseif at.action == "thread" then
        self._atUidump = at.uidump and true or nil
        self:showThread(at.threadId, at.page, at.subpage)
        self:_atLog("after-show " .. self:_stackDesc())
        UIManager:scheduleIn(4, function()
            self:_atLog("probe " .. self:_stackDesc())
            local boxes = 0
            if self._lastThreadWidget then
                boxes = self:_countTextBoxes(self._lastThreadWidget)
            end
            if boxes == 0 then
                local top = self:_topWidget()
                if top then
                    boxes = self:_countTextBoxes(top)
                end
            end
            -- Driver still checks for the historical "scrollprobe ok=true" line.
            self:_atLog("scrollprobe ok=" .. tostring(boxes > 0) .. " boxes=" .. tostring(boxes))
            self:_atLog("threadprobe ok=" .. tostring(boxes > 0) .. " boxes=" .. tostring(boxes))
            if at.modeltap and self._lastThreadWidget then
                local mb = self:_findButton(self._lastThreadWidget, "Model")
                if mb then
                    local sok, sock = pcall(require, "socket")
                    local clock = (sok and sock and sock.gettime) or os.clock
                    local t0 = clock()
                    mb.callback()
                    self:_atLog(string.format("modeltap ms=%.0f top=%s",
                        (clock() - t0) * 1000, self:_stackDesc()))
                else
                    self:_atLog("modeltap no-button")
                end
            end
            if at.topmenu and self._lastThreadWidget and self._lastThreadWidget.onTopSwipe then
                local ok_tm = self._lastThreadWidget:onTopSwipe(nil,
                    { direction = "down", pos = { x = 100, y = 5 } })
                self:_atLog("topmenu ok=" .. tostring(ok_tm))
            end
            if at.uidump and self._lastThreadWidget then
                local okdump, derr = pcall(function()
                    for _, ln in ipairs(self:_uidumpLines(self._lastThreadWidget)) do
                        self:_atLog(ln)
                    end
                end)
                if not okdump then
                    self:_atLog("uidump-error " .. tostring(derr))
                end
            end
            self:_atLog("done")
        end)
    elseif at.action == "threadclose" then
        self:showThread(at.threadId, at.page)
        self:_atLog("after-show " .. self:_stackDesc())
        UIManager:scheduleIn(4, function()
            local boxes = 0
            if self._lastThreadWidget then
                boxes = self:_countTextBoxes(self._lastThreadWidget)
            end
            self:_atLog("scrollprobe ok=" .. tostring(boxes > 0) .. " boxes=" .. tostring(boxes))
            local closed = false
            local btn = self._lastThreadWidget and (self:_findButton(self._lastThreadWidget, "Back")
                or self:_findButton(self._lastThreadWidget, "Close"))
            if btn and btn.callback then
                btn.callback()
                closed = true
            end
            self:_atLog("close-pressed=" .. tostring(closed))
            self:_atLog("done")
        end)
    elseif at.action == "listnext" then
        self:showThreads()
        self:_atLog("list-shown " .. self:_stackDesc())
        UIManager:scheduleIn(3, function()
            local pressed = false
            local btn = self._sidebarWidget and self:_findButton(self._sidebarWidget, "Next")
            if btn and btn.callback then
                btn.callback()
                pressed = true
            end
            self:_atLog("next-pressed=" .. tostring(pressed))
            self:_atLog("done")
        end)
    elseif at.action == "sidebaropen" then
        self:showThreads()
        self:_atLog("list-shown " .. self:_stackDesc())
        UIManager:scheduleIn(3, function()
            local tapped = false
            if self._sidebarFirstThreadTap then
                self._sidebarFirstThreadTap()
                tapped = true
            end
            self:_atLog("rowtap ok=" .. tostring(tapped))
            UIManager:scheduleIn(3, function()
                local boxes = 0
                if self._lastThreadWidget then
                    boxes = self:_countTextBoxes(self._lastThreadWidget)
                end
                self:_atLog("scrollprobe ok=" .. tostring(boxes > 0) .. " boxes=" .. tostring(boxes))
                self:_atLog("done")
            end)
        end)
    elseif at.action == "usage" then
        if at.limits then
            self._usageMetric = "limits"
        end
        self:showUsage()
        self:_atLog("after-show " .. self:_stackDesc())
        UIManager:scheduleIn(3, function()
            local boxes = 0
            if self._usageWidget then
                boxes = self:_countTextBoxes(self._usageWidget)
            end
            self:_atLog("usageprobe ok=" .. tostring(boxes > 0) .. " boxes=" .. boxes)
            self:_atLog("done")
        end)
    elseif at.action == "send" then
        local tid = at.threadId
        self:compose(tid, function()
            self:_atLog("send-after-callback")
        end)
        self:_atLog("after-compose " .. self:_stackDesc())
        UIManager:scheduleIn(4, function()
            self:_atLog("probe " .. self:_stackDesc())
            -- Top of stack is the VirtualKeyboard, not the dialog: search down.
            local dlg = nil
            local st = UIManager._window_stack
            if st then
                for i = #st, 1, -1 do
                    local w = st[i].widget
                    if type(w.getFields) == "function" and w.buttons then
                        dlg = w
                        break
                    end
                end
            end
            self:_atLog("compose-found=" .. tostring(dlg ~= nil))
            local sent = false
            if dlg then
                if dlg.input_fields and dlg.input_fields[1] and dlg.input_fields[1].setText then
                    dlg.input_fields[1]:setText(at.text or "autotest hello from device")
                end
                if dlg.buttons then
                    for _, row in ipairs(dlg.buttons) do
                        for _, b in ipairs(row) do
                            if b.text == "Send" and b.callback then
                                b.callback()
                                sent = true
                            end
                        end
                    end
                end
            end
            self:_atLog("send-pressed=" .. tostring(sent))
            self:_atLog("done")
        end)
    elseif at.action == "lagprobe" then
    -- Timing sweep: every user-visible tap, measured on device with a
    -- wall clock. Each step runs 1.2s after the previous so paints and
    -- polls settle between taps. Mutations are limited to a ping send
    -- and a pin/unpin round-trip on the connectivity test thread.
    do
        local sok, sock = pcall(require, "socket")
        local clock = (sok and sock and sock.gettime) or os.clock
        local conn_tid = at.threadId
        local rich_tid = at.richThreadId or conn_tid
        local function measure(name, fn)
            local t0 = clock()
            local ok, ret = pcall(fn)
            self:_atLog(string.format("LAG %s ms=%.0f ok=%s ret=%s",
                name, (clock() - t0) * 1000, tostring(ok), tostring(ret)))
            return ok, ret
        end
        local function dismissTop()
            local top = self:_topWidget()
            if top then
                UIManager:close(top, "full")
            end
            return true
        end
        local function dismissDialog()
            local st = UIManager._window_stack
            local closed = false
            if st then
                for i = #st, 1, -1 do
                    local w = st[i].widget
                    if type(w.getFields) == "function" and w.buttons then
                        UIManager:close(w, "full")
                        closed = true
                    end
                end
            end
            local top = self:_topWidget()
            if top and top ~= self._lastThreadWidget and top ~= self._sidebarWidget
                and top ~= self._usageWidget then
                UIManager:close(top, "full")
            end
            return closed
        end
        local function tapBtnAny(root, texts)
            if not root then
                return false
            end
            for _, tx in ipairs(texts) do
                local b = self:_findButton(root, tx)
                if b and b.callback then
                    b.callback()
                    return true
                end
            end
            return false
        end
        local function subtreeHasText(w, substr, depth, seen)
            if type(w) ~= "table" or depth > 5 or seen[w] then
                return false
            end
            seen[w] = true
            if type(w.text) == "string" and w.text:find(substr, 1, true) then
                return true
            end
            for _, v in pairs(w) do
                if type(v) == "table" and subtreeHasText(v, substr, depth + 1, seen) then
                    return true
                end
            end
            return false
        end
        local function findTapWithText(root, substr)
            local found = nil
            local seen = {}
            local function walk(w, depth)
                if found or type(w) ~= "table" or seen[w] or depth > 16 then
                    return
                end
                seen[w] = true
                if type(w.onTap) == "function" and subtreeHasText(w, substr, 0, {}) then
                    found = w.onTap
                    return
                end
                for _, v in pairs(w) do
                    if type(v) == "table" then
                        walk(v, depth + 1)
                    end
                    if found then
                        return
                    end
                end
            end
            walk(root, 0)
            return found
        end
        local function tapMenuItemExact(text)
            local top = self:_topWidget()
            if not top or type(top.item_table) ~= "table" then
                return false
            end
            for _, it in ipairs(top.item_table) do
                if it.text == text and it.callback then
                    it.callback()
                    return true
                end
            end
            return false
        end
        local function swipeThread(dir)
            local w = self._lastThreadWidget
            if w and w.onSwipe then
                w:onSwipe(nil, { direction = dir, pos = { x = 600, y = 800 } })
                return true
            end
            return false
        end
        local steps = {}
        local function step(name, fn)
            steps[#steps + 1] = { name = name, fn = fn }
        end
        step("net_sync", function() return http_json("GET", "/api/sync", nil, 3) ~= nil end)
        step("net_threads", function() return http_json("GET", "/api/threads", nil, 95) ~= nil end)
        step("net_detail_conn", function() return http_json("GET", "/api/t/" .. conn_tid, nil, 95) ~= nil end)
        step("net_detail_rich", function() return http_json("GET", "/api/t/" .. rich_tid, nil, 95) ~= nil end)
        step("net_usage30", function() return http_json("GET", "/api/usage?days=30", nil, 60) ~= nil end)
        step("net_limits", function() return http_json("GET", "/api/usage/limits", nil, 30) ~= nil end)
        step("net_projects", function() return http_json("GET", "/api/projects") ~= nil end)
        step("net_search", function() return http_json("GET", "/api/search?q=" .. form_encode("ping"), nil, 95) ~= nil end)
        step("net_live_conn", function() return http_json("GET", "/api/t/" .. conn_tid .. "/live", nil, 3) ~= nil end)
        step("sidebar_open_pf", function() self:showThreads(nil, nil, true) return true end)
        step("sidebar_next", function() return tapBtnAny(self._sidebarWidget, { "Next" }) end)
        step("sidebar_prev", function() return tapBtnAny(self._sidebarWidget, { "Prev", "Previous" }) end)
        step("sidebar_open_explicit", function() self:showThreads() return true end)
        step("rowtap_thread", function()
            if self._sidebarFirstThreadTap then
                self._sidebarFirstThreadTap()
                return true
            end
            return false
        end)
        step("thread_open_rich", function() self:showThread(rich_tid) return true end)
        step("swipe_prev1", function() return swipeThread("right") end)
        step("swipe_next1", function() return swipeThread("left") end)
        step("thread_p1_first_open", function() self:showThread(rich_tid, 1, "first") return true end)
        -- Page 1 opens on a long prompt spanning several subpages; walk
        -- forward until the "Worked ... >" fold header is on screen,
        -- expand it, collapse it, then keep paging.
        for k1 = 1, 12 do
            local kk1 = k1
            step("p1_next" .. kk1, function() return swipeThread("left") end)
            step("p1_fold_expand_scan" .. kk1, function()
                local cb = findTapWithText(self._lastThreadWidget, "Worked")
                if cb then cb() return true end
                return false
            end)
            step("p1_fold_collapse_scan" .. kk1, function()
                local cb = findTapWithText(self._lastThreadWidget, "Worked")
                if cb then cb() return true end
                return false
            end)
        end
        step("p1_swipe_prev", function() return swipeThread("right") end)
        step("p5_last_open", function() self:showThread(rich_tid, 5, "last") return true end)
        step("p5_swipe_turn", function() return swipeThread("left") end)
        step("model_tap", function()
            local mb = self:_findButton(self._lastThreadWidget, "Model")
            if mb then mb.callback() return true end
            return false
        end)
        step("model_dismiss", dismissTop)
        step("actions_open", function() return tapBtnAny(self._lastThreadWidget, { "Actions" }) end)
        step("actions_dismiss", dismissTop)
        step("reload_tap", function() return tapBtnAny(self._lastThreadWidget, { "Reload" }) end)
        step("compose_open", function()
            local cb = findTapWithText(self._lastThreadWidget, "Message...")
                or findTapWithText(self._lastThreadWidget, "Draft:")
            if cb then cb() return true end
            return false
        end)
        step("compose_dismiss", dismissDialog)
        step("back_tap", function()
            local w = self._lastThreadWidget
            local r = tapBtnAny(w, { "Back" })
            -- Back clears _lastThreadWidget by design (failed reopen
            -- must not strand the user); remember it for the reuse
            -- shortcut's identity check in paint_first_cached.
            self._lastThreadWidgetClosed = w
            return r
        end)
        step("thread_p2_cold", function() self:showThread(rich_tid, 2, "first") return true end)
        step("back_tap2", function()
            local w = self._lastThreadWidget
            local r = tapBtnAny(w, { "Back" })
            self._lastThreadWidgetClosed = w
            return r
        end)
        step("thread_p2_cached", function() self:showThread(rich_tid, 2, "first") return true end)
        step("back_tap3", function() return tapBtnAny(self._lastThreadWidget, { "Back" }) end)
        step("usage_open", function() self:showUsage() return true end)
        step("usage_limits_tab", function() return tapBtnAny(self._usageWidget, { "Limits", "[Limits]" }) end)
        step("usage_tokens_tab", function() return tapBtnAny(self._usageWidget, { "Tokens", "[Tokens]" }) end)
        step("usage_period7", function() return tapBtnAny(self._usageWidget, { "7d", "[7d]" }) end)
        step("usage_drill", function()
            local cb = findTapWithText(self._usageWidget, " tok")
            if cb then cb() return true end
            return false
        end)
        step("usage_drill_back", function() return tapBtnAny(self._usageWidget, { "Back" }) end)
        step("usage_close", function() return tapBtnAny(self._usageWidget, { "Close" }) end)
        step("search_submit", function()
            self._searchQuery = "ping"
            self:showThreads()
            return true
        end)
        step("search_clear", function()
            self._searchQuery = nil
            self:showThreads(nil, true)
            return true
        end)
        step("newthread_open", function() self:newThreadFlow() return true end)
        step("newthread_dismiss", dismissTop)
        step("send_ping", function()
            local sent = false
            self:compose(conn_tid, function() end)
            local st = UIManager._window_stack
            local dlg = nil
            if st then
                for i = #st, 1, -1 do
                    local w = st[i].widget
                    if type(w.getFields) == "function" and w.buttons then
                        dlg = w
                        break
                    end
                end
            end
            if dlg then
                if dlg.input_fields and dlg.input_fields[1] and dlg.input_fields[1].setText then
                    dlg.input_fields[1]:setText("lagprobe ping")
                end
                if dlg.buttons then
                    for _, row in ipairs(dlg.buttons) do
                        for _, b in ipairs(row) do
                            if b.text == "Send" and b.callback then
                                b.callback()
                                sent = true
                            end
                        end
                    end
                end
            end
            return sent
        end)
        step("pin_open", function()
            self:showThreadActions({ threadId = conn_tid, title = "lagprobe",
                pinned = false, settled = false, snoozed = false, archived = false }, nil)
            return true
        end)
        step("pin_tap", function() return tapMenuItemExact("Pin") end)
        step("unpin_open", function()
            self:showThreadActions({ threadId = conn_tid, title = "lagprobe",
                pinned = true, settled = false, snoozed = false, archived = false }, nil)
            return true
        end)
        step("unpin_tap", function() return tapMenuItemExact("Unpin") end)
        step("unpin_confirm", function() return tapMenuItemExact("Unpin") end)
        step("snooze_open", function()
            self:showThreadActions({ threadId = conn_tid, title = "lagprobe",
                pinned = false, settled = false, snoozed = false, archived = false }, nil)
            return true
        end)
        step("snooze_tap", function() return tapMenuItemExact("Snooze 1 hour") end)
        step("wake_open", function()
            self:showThreadActions({ threadId = conn_tid, title = "lagprobe",
                pinned = false, settled = false, snoozed = true, archived = false }, nil)
            return true
        end)
        step("wake_tap", function() return tapMenuItemExact("Wake now") end)
        local idx = 0
        local function nextStep()
            idx = idx + 1
            local s = steps[idx]
            if not s then
                self:_atLog("done")
                return
            end
            UIManager:scheduleIn(1.2, function()
                measure(s.name, s.fn)
                nextStep()
            end)
        end
        nextStep()
    end
    else
        self:_atLog("unknown action")
        self:_atLog("done")
    end
end

function AgentCompanion:_syncFetch(fresh_ok_sec)
    if self:_isMachineHub() then
        local parts, any_ok, errs = {}, false, {}
        for index, entry in ipairs(self._machines) do
            local child = self:_machineSession(index)
            local version, reachable, err = child:_syncFetch(fresh_ok_sec)
            if reachable or version then any_ok = true end
            if err then errs[#errs + 1] = entry.name .. ": " .. tostring(err) end
            parts[#parts + 1] = entry.name .. "=" .. tostring(version or "")
        end
        local result = table.concat(parts, "|")
        return result, any_ok,
            (#errs > 0 and table.concat(errs, "; ") or nil)
    end
    -- Explicit opens pass a freshness window: a sync probe that
    -- succeeded seconds ago (sidebar poll, just-closed screen) does
    -- not need repeating before the real fetch, which will fail
    -- honestly on its own if the server dropped in between.
    if fresh_ok_sec and self._lastSyncOkAt
        and os.time() - self._lastSyncOkAt < fresh_ok_sec
        and self._lastSyncVersion then
        return self._lastSyncVersion, true, nil
    end
    -- Second return: whether any base answered at all (distinguishes
    -- "server down" from "endpoint returned no version").
    local sd, serr = http_json("GET", "/api/sync", nil, 3)
    if sd and type(sd.version) == "string" and sd.version ~= "" then
        self._lastSyncOkAt = os.time()
        self._lastSyncVersion = sd.version
        return sd.version, true, nil
    end
    return nil, sd ~= nil, serr
end

-- Sidebar live-sync loop: poll the companion fingerprint every 5s and
-- re-render ONLY when something changed (e-ink flash avoidance). The
-- generation counter cancels the loop when the sidebar closes/reopens.
function AgentCompanion:_scheduleSidebarPoll(gen, fails)
    fails = fails or 0
    local delay
    if fails > 0 then
        local delays = { 3, 5, 10, 20, 30 }
        delay = delays[fails + 1] or 30
    else
        -- Idle backoff: quiet periods poll at 20s instead of 3s forever
        -- (battery). _syncIdle grows on unchanged polls/over-dialog pauses.
        -- Running-aware floor: while anything visible is running,
        -- snoozed or waiting, cap the delay at 5s so finishes and
        -- approvals land in seconds, not up to ~27s. Cheap now that
        -- /api/sync carries a visible-version hash (no payload
        -- refetch unless something on screen would change).
        local idle_delays = { 3, 5, 10, 15, 20 }
        delay = idle_delays[math.min((self._syncIdle or 0) + 1, #idle_delays)]
        if delay > 5 and self._sidebarData then
            for _, tt10 in ipairs(self._sidebarData.threads or {}) do
                if tt10.status == "running" or tt10.snoozed or tt10.waitingForInput then
                    delay = 5
                    break
                end
            end
        end
    end
    UIManager:scheduleIn(delay, function()
        if gen ~= self._syncGen or not self._sidebarWidget
            or not self:_inStack(self._sidebarWidget) then
            return
        end
        -- Pause while a menu/dialog/note sits over the sidebar: rendering
        -- now would bury it and resurface it stale when the sidebar closes.
        local top = self:_topWidget()
        if top and top ~= self._sidebarWidget then
            self._syncIdle = math.min((self._syncIdle or 0) + 1, 4)
            self:_scheduleSidebarPoll(gen, fails)
            return
        end
        local version, reachable_now = self:_syncFetch()
        if gen ~= self._syncGen or not self._sidebarWidget then
            return
        end
        if version and version ~= self._syncVersion then
            -- _syncVersion advances inside showThreads only after a
            -- successful fetch, so a failed refresh retries next poll
            -- instead of permanently skipping the change.
            self._syncLabel = _("Synced ") .. os.date("%H:%M:%S")
            self._syncOfflineNotified = false
            self._offlineRendered = false
            self._syncIdle = 0
            self:showThreads(true)
        elseif version then
            self._syncOfflineNotified = false
            self._offlineRendered = false
            self._syncIdle = (self._syncIdle or 0) + 1
            -- Silent long-running work (or a snooze counting down)
            -- emits no events, so the seq never moves and elapsed /
            -- wake labels would freeze. Force a refetch every ~20s
            -- while any visible thread is running or snoozed.
            local need_tick = false
            if os.time() - (self._sidebarLastFetchAt or 0) >= 20 and self._sidebarData then
                for _, tt9 in ipairs(self._sidebarData.threads or {}) do
                    if (tt9.status or "") == "running" or tt9.snoozed then
                        need_tick = true
                        break
                    end
                end
            end
            if need_tick then
                self._syncLabel = _("Synced ") .. os.date("%H:%M:%S")
                self._syncIdle = 0
                self:showThreads(true)
            else
                self:_scheduleSidebarPoll(gen, 0)
            end
        elseif fails < 12 then
            -- Companion unreachable: retry with backoff (5s/10s/20s/30s...),
            -- no error popup; the current list stays on screen. The sync
            -- label flips to Offline on the first failure (rendered once
            -- from cache) so a frozen list does not look live.
            if fails == 0 then
                self._syncLabel = _("Offline - tap Refresh")
                if not self._syncOfflineNotified then
                    self._syncOfflineNotified = true
                    show_note(_("Offline - tap Refresh"))
                end
                if self._sidebarData and not self._offlineRendered then
                    self._offlineRendered = true
                    self:showThreads(nil, true)
                    return
                end
            end
            self:_scheduleSidebarPoll(gen, fails + 1)
        elseif not self._syncOfflineNotified then
            self._syncOfflineNotified = true
            show_note(_("Offline - tap Refresh"))
            -- Poll stops at the cap; onResume (wake) or a manual
            -- Refresh restarts it.
        end
    end)
end

-- Row actions (hold a chat row): Pin/Unpin, Settle/Unsettle, Snooze presets
-- or Wake now. Mirrors the T3 sidebar row context actions.
local function groupBody(target, expected)
    return "action=group&group=" .. form_encode(target and json.encode(target) or "null")
        .. "&expectedGroup=" .. form_encode(expected and json.encode(expected) or "null")
end

local function groupNameDialog(group, submit)
    local dialog
    local function save()
        local name = dialog_text_of(dialog):match("^%s*(.-)%s*$")
        if name == "" or trunc_cp(name, 80) ~= name then
            return show_error(_("Enter a group name of 1 to 80 characters."))
        end
        UIManager:close(dialog, "full")
        submit({ id = group and group.id, name = name, icon = group and group.icon })
    end
    dialog = MultiInputDialog:new{
        title = group and _("Edit group") or _("New group"),
        fields = { { text = group and group.name or "", label = _("Group name") } },
        buttons = { {
            { text = _("Cancel"), callback = function() UIManager:close(dialog, "full") end },
            { text = _("Save"), callback = save },
        } },
        enter_callback = save,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function groupMenu(title, items)
    local menu
    for _, item in ipairs(items) do
        local run = item.callback
        item.callback = function()
            UIManager:close(menu, "full")
            if run then run() end
        end
    end
    menu = Menu:new{ title = title, item_table = items,
        width = Screen:getWidth(), height = Screen:getHeight() }
    UIManager:show(menu, "full")
end

function AgentCompanion:showGroupActions(e)
    local g, all, pins = e.group, {}, {}
    if self._groupIcons[g.id] then
        g = { id = g.id, name = g.name, icon = self._groupIcons[g.id] }
    end
    for memberIndex, t in ipairs(self._sidebarData.threads) do
        if t.group and t.group.id == g.id then
            all[#all + 1] = t
            if t.pinned then pins[#pins + 1] = t end
        end
    end
    local function apply(rows, body, target)
        local loading = InfoMessage:new{ text = _("Working...") }
        UIManager:show(loading)
        local done, failure = 0, nil
        for memberIndex, t in ipairs(rows) do
            local session = self
            if t._machineIndex then session = self:_machineSession(t._machineIndex) end
            if not session then failure = _("Machine unavailable") break end
            local resp, err = session:fetchJson("POST", "/api/t/" .. t.threadId .. "/action",
                body or groupBody(target, t.group), 60)
            if not resp or not resp.ok then
                failure = (resp and resp.note) or err or _("Action failed")
                break
            end
            done = done + 1
        end
        UIManager:close(loading)
        self:showThreads()
        if failure then show_error(done .. "/" .. #rows .. " updated. " .. tostring(failure)) end
    end
    local items, destinations, seen = {}, {}, {}
    for memberIndex, t in ipairs(all) do
        local pid, index = t.projectId, t._machineIndex
        local key = tostring(index) .. ":" .. tostring(pid)
        if pid and not seen[key] then
            seen[key] = true
            local label = (t.projectName or pid) .. (t._machineName and (" / " .. t._machineName) or "")
            destinations[#destinations + 1] = { text = label, callback = function()
                local session = self
                if index then session = self:_machineSession(index) end
                if not session then return show_error(_("Machine unavailable")) end
                session._machineChoiceForNew = true
                session:newThreadFlow(g, pid)
            end }
        end
    end
    if #destinations > 0 then
        items[1] = { text = _("New thread in group"), callback = function()
            if #destinations == 1 then return destinations[1].callback() end
            groupMenu(_("New thread in group"), destinations)
        end }
    end
    local function action(label, body, rows, confirm)
        local function run() apply(rows or e.members, body) end
        items[#items + 1] = { text = label, callback = function()
            if not confirm then return run() end
            groupMenu(label .. " (" .. #rows .. ")?", {
                { text = label, callback = run }, { text = _("Cancel") },
            })
        end }
    end
    if e.section == "pinned" then
        action(_("Unpin group"), "action=unpin", pins, true)
    elseif e.section == "active" then
        action(_("Pin group"), "action=pin")
    end
    if e.section == "settled" then
        action(_("Reopen group"), "action=unsettle")
    else
        action(_("Settle group"), "action=settle")
    end
    if e.section == "snoozed" then
        action(_("Wake group"), "action=wake")
    else
        items[#items + 1] = { text = _("Snooze group"), callback = function()
            local choices = {}
            for _, option in ipairs({
                { _("1 hour"), iso_after(3600) }, { _("Tonight"), iso_today_at(22) },
                { _("Tomorrow"), iso_today_at(9) }, { _("Indefinitely"), "9999-12-31T23:59:59Z" },
            }) do
                local until_at = option[2]
                choices[#choices + 1] = { text = option[1], callback = function()
                    apply(e.members, "action=snooze&snoozeUntil=" .. form_encode(until_at))
                end }
            end
            groupMenu(_("Snooze group"), choices)
        end }
    end
    items[#items + 1] = { text = _("Edit group"), callback = function()
        groupNameDialog(g, function(target) apply(all, nil, target) end)
    end }
    action(_("Ungroup threads"), nil, all, true)
    groupMenu(g.name, items)
end

function AgentCompanion:showThreadActions(t, after_fn)
    local tid = t.threadId or t.id or ""
    local items = {}
    local menu
    -- Landing after a successful action: back to the open thread when
    -- invoked from thread view, otherwise the refreshed sidebar.
    local function land()
        if after_fn then
            after_fn()
        else
            self:showThreads()
        end
    end
    -- R20 cleanup: both helpers delegate to post_note (was two
    -- byte-identical copies of loading/POST/decode/land/note).
    local function act_item(label, action, extra_body)
        items[#items + 1] = {
            text = label,
            callback = function()
                UIManager:close(menu, "full")
                local body = "action=" .. form_encode(action) .. (extra_body or "")
                post_note(tid, body, land)
            end,
        }
    end
    local function do_post(body)
        post_note(tid, body, land)
    end
    if t.archived then
        act_item(_("Unarchive"), "unarchive")
    else
    if t.pinned then
        items[#items + 1] = {
            text = _("Unpin"),
            callback = function()
                UIManager:close(menu)
                local cmenu
                local okc, merrc = pcall(function()
                    cmenu = Menu:new{
                        title = _("Unpin this thread?"),
                        item_table = {
                            { text = _("Unpin"), callback = function()
                                UIManager:close(cmenu, "full")
                                do_post("action=unpin")
                            end },
                            { text = _("Cancel"), callback = function()
                                UIManager:close(cmenu, "full")
                            end },
                        },
                        width = Screen:getWidth(),
                        height = Screen:getHeight(),
                    }
                    UIManager:show(cmenu, "full")
                end)
                if not okc then
                    show_error("Menu error: " .. tostring(merrc))
                end
            end,
        }
    else
        act_item(_("Pin"), "pin")
    end
    if t.settled then
        act_item(_("Unsettle"), "unsettle")
    else
        act_item(_("Settle"), "settle")
    end
    if t.snoozed then
        act_item(_("Wake now"), "wake")
    else
        act_item(_("Snooze 1 hour"), "snooze", "&snoozeUntil=" .. form_encode(iso_after(3600)))
        act_item(_("Snooze until tonight"), "snooze", "&snoozeUntil=" .. form_encode(iso_today_at(22)))
        act_item(_("Snooze until tomorrow"), "snooze", "&snoozeUntil=" .. form_encode(iso_today_at(9)))
        act_item(_("Snooze indefinitely"), "snooze", "&snoozeUntil=" .. form_encode("9999-12-31T23:59:59Z"))
    end
    if not t.parentThreadId or t.parentThreadId == "" then
        local group_label = t.group and _("Move to group") or _("Add to group")
        items[#items + 1] = { text = group_label, callback = function()
            UIManager:close(menu, "full")
            local function join(g) do_post(groupBody(g, t.group)) end
            local choices, seen = {}, {}
            local data = (self._ownerAgent or self)._sidebarData
            for _, row in ipairs(data and data.threads or {}) do
                local g = row.group
                if g and not seen[g.id] and (not t.group or g.id ~= t.group.id) then
                    seen[g.id] = true
                    choices[#choices + 1] = { text = g.name, callback = function() join(g) end }
                end
            end
            if #choices == 0 then return groupNameDialog(nil, join) end
            choices[#choices + 1] = { text = _("New group..."), callback = function() groupNameDialog(nil, join) end }
            groupMenu(group_label, choices)
        end }
        if t.group then
            items[#items + 1] = { text = _("Remove from group"), callback = function()
                UIManager:close(menu, "full")
                do_post(groupBody(nil, t.group))
            end }
        end
    end
    act_item(_("Archive"), "archive")
    items[#items + 1] = {
        text = _("Rename..."),
        callback = function()
            UIManager:close(menu, "full")
            local dialog
            local function dtext()
                local okf, fields = pcall(function() return dialog:getFields() end)
                if okf and type(fields) == "table" and type(fields[1]) == "string" then
                    return fields[1]
                end
                return ""
            end
            local function do_submit()
                local txt = dtext()
                UIManager:close(dialog, "full")
                if txt and txt ~= "" then
                    do_post("action=rename&title=" .. form_encode(txt))
                else
                    show_error(_("Title cannot be empty"))
                end
            end
            dialog = MultiInputDialog:new{
                title = _("Rename thread"),
                fields = {
                    { text = tostring(t.title or ""), hint = _("New title"),
                      label = _("Title") },
                },
                buttons = {
                    { { text = _("Cancel"), callback = function() UIManager:close(dialog, "full") end },
                      { text = _("Rename"), callback = do_submit, hold_callback = do_submit } },
                },
                enter_callback = do_submit,
            }
            UIManager:show(dialog)
            dialog:onShowKeyboard()
        end,
    }
    act_item(_("Regenerate title"), "regen_title")
    -- Sidebar records carry status="running" but no running field;
    -- thread-view records carry running. Gate on both shapes.
    if not t.running and t.status ~= "running" then
        act_item(_("Mark unread"), "mark_unread")
    end
    items[#items + 1] = {
        text = _("Fork thread"),
        callback = function()
            UIManager:close(menu, "full")
            local loading = InfoMessage:new{ text = _("Forking...") }
            UIManager:show(loading)
            local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/action", "action=fork", 60)
            UIManager:close(loading)
            local new_id = nil
            if resp and resp.ok and type(resp.note) == "string" then
                new_id = resp.note:match("^Fork created|(.+)$")
            end
            if resp and resp.ok == false then
                show_error(tostring(resp.note or "Fork failed"))
            elseif resp and new_id then
                self:showThread(new_id)
                show_note(_("Fork created"))
            elseif resp then
                -- Server said ok but sent no id we can parse: say so
                -- instead of pretending the fork was opened.
                show_note(_("Fork created - find it in the thread list"))
                land()
            else
                show_error(_("Fork failed: ") .. tostring(rerr))
            end
        end,
    }
    items[#items + 1] = {
        text = _("Auto-settle behavior..."),
        callback = function()
            UIManager:close(menu)
            local smenu
            local sitems = {
                { text = _("Follow settings") .. (t.autoSettle == true and " [now]" or ""), callback = function()
                    UIManager:close(smenu, "full")
                    if t.autoSettle == true then
                        show_note(_("Already following settings"))
                    else
                        do_post("action=auto_settle&enabled=true")
                    end
                end },
                { text = _("Never auto-settle") .. (t.autoSettle == false and " [now]" or ""), callback = function()
                    UIManager:close(smenu, "full")
                    if t.autoSettle == false then
                        show_note(_("Auto-settle already off"))
                    else
                        do_post("action=auto_settle&enabled=false")
                    end
                end },
                { text = _("Cancel"), callback = function()
                    UIManager:close(smenu)
                    self:showThreadActions(t, after_fn)
                end },
            }
            local oks2, merrs2 = pcall(function()
                smenu = Menu:new{
                    title = _("Auto-settle behavior"),
                    item_table = sitems,
                    width = Screen:getWidth(),
                    height = Screen:getHeight(),
                }
                UIManager:show(smenu, "full")
            end)
            if not oks2 then
                show_error("Menu error: " .. tostring(merrs2))
            end
        end,
    }
    end
    items[#items + 1] = {
        text = _("Cancel"),
        callback = function()
            UIManager:close(menu, "full")
        end,
    }
    local ok, merr = pcall(function()
        menu = Menu:new{
            title = trunc_cp(tostring(t.title or tid or "?"), 40),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not ok then
        show_error("Menu error: " .. tostring(merr))
    end
end

function AgentCompanion:showSearchInput()
    local dialog
    local function apply_query(query)
        UIManager:close(dialog, "ui")
        self._searchResults = nil
        self._searchQuery = query
        self._searchDegradedFor = nil
        self._sidebarPage = 1
        -- A query can change the header/page without changing the matching IDs.
        self._sidebarHash = nil
        self:showThreads(nil, true)
    end
    local function do_search()
        local txt = ""
        local ok_fields, fields = pcall(function()
            return dialog:getFields()
        end)
        if ok_fields and type(fields) == "table" and type(fields[1]) == "string" then
            txt = fields[1]
        end
        local q = txt:match("^%s*(.-)%s*$") or ""
        apply_query(q ~= "" and q or nil)
    end
    dialog = MultiInputDialog:new{
        title = _("Search threads"),
        fields = {
            {
                text = self._searchQuery or "",
                hint = _("Title, project, content, model, provider"),
                label = _("Search"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog, "ui")
                    end,
                },
                {
                    text = _("Clear"),
                    callback = function()
                        apply_query(nil)
                    end,
                },
                {
                    text = _("Search"),
                    callback = do_search,
                },
            },
        },
        enter_callback = do_search,
    }
    -- Limit the keyboard's flashing refresh to this dialog's normal UI
    -- update. Leave global KOReader keyboard preferences untouched.
    local field = dialog.input_fields and dialog.input_fields[1]
    local keyboard = field and field.keyboard
    if keyboard and keyboard._refresh then
        local refresh = keyboard._refresh
        keyboard._refresh = function(kb, _, fullscreen)
            return refresh(kb, false, fullscreen)
        end
    end
    UIManager:show(dialog, "ui")
    dialog:onShowKeyboard()
end

-- A group spans machines by ID. Snoozed and Settled have separate,
-- initially closed outlines. Pinned and Active share their toggle.
local function groupStatus(members)
    local best, label = 99, nil
    for memberIndex, t in ipairs(members) do
        local rank, text
        if t.waitingKind == "user_input" then rank, text = 1, _("Needs input")
        elseif t.waitingForInput then rank, text = 2, _("Approval")
        elseif t.sidebarState == "request" then rank, text = 3, _("Request")
        elseif t.sidebarState == "limited" then rank, text = 3, _("Limited")
        elseif t.attention == "failed" then rank, text = 4, _("Failed")
        elseif t.waitingOnTask then rank, text = 6, _("Waiting")
        elseif t.status == "running" then rank, text = 5, _("Working")
        elseif t.unread then rank, text = 7, _("Unread") end
        if rank and rank < best then best, label = rank, text end
    end
    return label
end

local function appendGroups(self, entries, list, section, searching, totals)
    local groups, blocks, singles = {}, {}, {}
    local groupsFirst = section == "active" or section == "snoozed"
    for _, t in ipairs(list) do
        local g = t.group
        if g then
            if not groups[g.id] then
                local aside = section == "settled" or section == "snoozed"
                local key = (aside and section .. ":" or "") .. g.id
                local toggled = self._groupToggles[key] == true
                local collapsed = aside ~= toggled
                if searching then
                    self._searchGroupToggles = self._searchGroupToggles or {}
                    collapsed = self._searchGroupToggles[key] == true
                end
                groups[g.id] = { kind = "group", group = g, section = section,
                    key = key, members = {}, collapsed = collapsed }
                blocks[#blocks + 1] = groups[g.id]
            end
            local members = groups[g.id].members
            members[#members + 1] = t
        else
            local dest = groupsFirst and singles or blocks
            dest[#dest + 1] = { kind = "thread", t = t }
        end
    end
    for _, e in ipairs(blocks) do
        entries[#entries + 1] = e
        if e.group then
            local icon = self._groupIcons[e.group.id]
            local mark = icon and (icon.text or icon.emoji or icon.name)
            e.label = (mark and (tostring(mark) .. "  ") or "") .. e.group.name
            local partial = totals and totals[e.group.id] > #e.members
            e.badge = (e.collapsed and groupStatus(e.members)) or (tostring(#e.members) .. (partial and "+" or ""))
            if not e.collapsed then
                for _, t in ipairs(e.members) do
                    entries[#entries + 1] = { kind = "thread", t = t }
                end
            end
        end
    end
    for _, e in ipairs(singles) do entries[#entries + 1] = e end
end

function AgentCompanion:showThreads(auto, local_render, paint_first)
    if self._ownerAgent then
        return self._ownerAgent:showThreads(auto, local_render, paint_first)
    end
    local is_hub = self:_isMachineHub()
    -- A deferred paint-first refresh can race a tap on Search. The regular
    -- poll is already scheduled and will resume when the modal closes.
    if auto and self._sidebarWidget then
        local top = self:_topWidget()
        if top and top ~= self._sidebarWidget then return end
    end
    if is_hub and not self:_validMachines() then
        if not auto then
            show_error(_("Check machines in config.lua. Each needs a unique name and a companion URL with its own token."))
        end
        return
    end
    if is_hub then self._activeThreadSession = nil end
    close_note()
    -- R19 QA: surface a broken config.lua instead of a generic
    -- "no address tried" connection error. Set in init(); the
    -- comment there always intended this surfacing, it was unwired.
    if self._configError and not auto then
        show_error(_("T3 Kindle: config.lua problem\n") ..
            tostring(self._configError) ..
            _("\nFix the file in the plugin folder, then reopen."))
    end
    if not auto and not local_render then
        self._swipedTid = nil
    end
    self._syncGen = (self._syncGen or 0) + 1
    local sync_gen = self._syncGen
    local data, err
    -- Paint-first after restart: seed from the disk cache and render
    -- it immediately; a background auto-refresh follows right after
    -- the paint (scheduled at the end of this function).
    local seeded = false
    local pfirst_cached = false
    if paint_first and not auto and not local_render and self._sidebarData
        and not (self._searchQuery and self._searchQuery ~= "") then
        -- Entry-point opens (menu/dispatcher/Quick Action) paint the
        -- in-memory list instantly; the sync poll 3s later fetches
        -- only if the server version actually moved.
        pfirst_cached = true
        self._syncIdle = 0
    end
    if not is_hub and not auto and not local_render and not self._sidebarData then
        local payload, at_old, seq_old = sidebar_disk_load(self)
        if payload then
            self._sidebarData = payload
            self._sidebarLastFetchAt = tonumber(at_old or 0) or 0
            self._sidebarDiskSeq = seq_old
            self._sidebarDiskAt = tonumber(at_old or 0) or 0
            self._syncLabel = _("Synced ") .. os.date("%H:%M:%S", self._sidebarLastFetchAt)
            seeded = true
        end
    end
    -- Explicit-open paint-first (speed pass 2026-12-17): when a list
    -- is already in memory and this is an explicit open (not forced
    -- local_render), paint it instantly and refresh behind, instead
    -- of sync-probe + full threads fetch before the first pixel.
    -- Measured: explicit open 180-260ms -> target <80ms (same pattern
    -- as Back). The scheduled refresh re-renders only if the list
    -- actually changed (existing hash gate in the poll/render path).
    -- Searching always fetches (server content search), never paint-first.
    -- Stub-scheduleIn guard (pf_probe_done): tests swap fixtures
    -- for the same ids within a second and expect fresh
    -- fetches/failures, so the shortcut is device-only.
    pf_probe_done(self)
    local explicit_pfirst = false
    if not auto and not local_render and not paint_first
        and self._sidebarData and not self._pfProbeDone
        and not (self._searchQuery and self._searchQuery ~= "") then
        explicit_pfirst = true
    end
    -- R9 in-stack reuse: the sidebar widget from before the thread
    -- is still in the stack (rowtap no longer closes it). When this
    -- is a paint-first open (Back) or local render, the hash of all
    -- visible fields is unchanged, and no swipe strip was just
    -- cleared by this call (Back preserves _swipedTid; explicit
    -- opens clear it at the top), bring the existing widget back to
    -- the front instead of rebuilding ~30 rows (~200ms -> ~0ms).
    -- The scheduled refresh behind still runs; the auto poll
    -- hash-gates its repaint like always. Widget is NEVER closed
    -- first: close() frees TextBoxWidget._bb and a freed widget
    -- cannot be re-shown (device crash 2026-12-17).
    local swiped_cleared = (not paint_first and not auto and not local_render)
        and self._sidebarWidget ~= nil or false
    if (local_render or seeded or pfirst_cached or explicit_pfirst)
        and self._sidebarData then
        -- Pure local re-render (chevron / page / search-clear taps): reuse
        -- the last fetched list; no network round-trip, no loading flash.
        data = self._sidebarData
    elseif is_hub then
        local loading
        if not auto and not self._sidebarData then
            loading = InfoMessage:new{ text = _("Loading threads...") }
            UIManager:show(loading)
            UIManager:forceRePaint()
        end
        data, err = self:_fetchAllThreads()
        if loading then UIManager:close(loading) end
        if not data then
            if auto then
                self:_scheduleSidebarPoll(sync_gen)
            else
                show_error(_("T3 Kindle: connection failed\n")
                    .. tostring(err or "No machine reachable."))
            end
            return
        end
        self._sidebarData = data
        self._sidebarLastFetchAt = os.time()
        self._syncVersion = data.seq
        self._syncLabel = _("Synced ") .. os.date("%H:%M:%S")
    else
    local loading
    -- No loading paint when a cached list exists: the fetch replaces
    -- the current screen in one paint instead of paint-fetch-paint.
    if not auto and not self._sidebarData then
        loading = InfoMessage:new{ text = _("Loading threads...") }
        UIManager:show(loading)
        UIManager:forceRePaint()
    end
    -- Live-sync baseline captured BEFORE the (slow) threads fetch: an
    -- event landing mid-fetch then differs from the baseline and triggers
    -- one more refetch instead of being permanently skipped. Assigned to
    -- _syncVersion only after the fetch succeeds, so failures retry.
    local baseline_version, baseline_reachable, baseline_err = self:_syncFetch(8)
    if not baseline_reachable then
        if loading then UIManager:close(loading) end
        -- Fail fast: no base answered the 3s probe, so the 95s fetch per
        -- base would only burn minutes on dead/stale addresses.
        if auto then
            self:_scheduleSidebarPoll(sync_gen)
        else
            show_error(_("T3 Kindle: connection failed\n")
                .. tostring(baseline_err or "PC companion unreachable on all addresses."))
        end
        return
    end
    data, err = http_json("GET", "/api/threads", nil, 95)
    if loading then
        UIManager:close(loading)
    end
    if not data then
        if auto then
            -- Live-sync refresh failed: keep the current list on screen and
            -- retry on the next poll instead of popping an error dialog.
            self:_scheduleSidebarPoll(sync_gen)
        else
            show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
        end
        return
    end
    self._sidebarData = data
    self._sidebarLastFetchAt = os.time()
    -- Persist for instant paint after restart, at most once a
    -- minute (the encode costs a few hundred ms on this CPU).
    if data.seq ~= self._sidebarDiskSeq
        and os.time() - (self._sidebarDiskAt or 0) >= 60 then
        sidebar_disk_save(self, data)
    end
    if baseline_version then
        -- Never mark a baseline newer than the payload's build seq
        -- as synced: the server cache can lag the newest event, and
        -- claiming that seq would skip the refetch that picks it up.
        local pv = type(data.seq) == "string" and data.seq or nil
        local bn, pn = tonumber(baseline_version), tonumber(pv or "")
        if bn and pn and pn < bn then
            self._syncVersion = pv
        else
            self._syncVersion = baseline_version
        end
        self._syncLabel = _("Synced ") .. os.date("%H:%M:%S")
    end
    end

    -- Search filter (title/project/model/provider), applied before bucketing
    -- so shelf counts reflect the matches.
    local query = self._searchQuery
    local searching = query ~= nil and query ~= ""
    local search_transition = searching or self._sidebarSearching
    self._sidebarSearching = searching
    if not searching then self._searchResults = nil end
    -- R19 QA: a mistyped payload (threads as string/object) used to
    -- brick the sidebar for the session via ipairs() outside any
    -- pcall, after _sidebarData was already stored. Type-check like
    -- the search path does; degrade to an honest empty list.
    local thread_list = data.threads
    if type(thread_list) ~= "table" then
        thread_list = {}
    end
    if data.waiting ~= nil and type(data.waiting) ~= "table" then
        data.waiting = {}
    end
    if data.archived ~= nil and type(data.archived) ~= "table" then
        data.archived = {}
    end
    if not self._groupToggles then
        self._groupToggles = {}
        local file = io.open(self._settingsDir .. self._storagePrefix .. "group-toggles.txt", "r")
        if file then
            for key in file:lines() do self._groupToggles[key] = true end
            file:close()
        end
    end
    if not searching then self._searchGroupToggles = nil end
    self._groupIcons = {}
    for _, t in ipairs(thread_list) do
        local g = t.group
        if type(g) ~= "table" or type(g.id) ~= "string" or type(g.name) ~= "string" then
            t.group = nil
        elseif type(g.icon) == "table" and not self._groupIcons[g.id] then
            self._groupIcons[g.id] = g.icon
        end
    end
    if is_hub and self._machineFilter then
        local only = {}
        for _, t in ipairs(thread_list) do
            if t._machineIndex == self._machineFilter then
                only[#only + 1] = t
            end
        end
        thread_list = only
    end
    if searching then
        -- Server search covers message content too; fall back to the
        -- client-side title/project/model filter if it is unavailable.
        local search_ids = nil
        -- Paging through the same snapshot must never wait for Wi-Fi.
        -- A new submit or sidebar fetch always rechecks message content.
        local previous = local_render and self._searchResults
        local sd
        if not is_hub then
            if previous and previous.query == query and previous.data == data then
                sd = previous.response
            else
                sd = http_json("GET", "/api/search?q=" .. form_encode(query), nil, 3)
                self._searchResults = { query = query, data = data, response = sd }
            end
        end
        local complete = is_hub or (sd and type(sd.threadIds) == "table" and sd.contentOk ~= false)
        if complete then
            self._searchDegradedFor = nil
        elseif self._searchDegradedFor ~= query then
            self._searchDegradedFor = query
            UIManager:scheduleIn(0.4, function()
                if self._searchQuery == query and self._searchDegradedFor == query then
                    show_note(_("Search limited: content search unavailable"))
                end
            end)
        end
        if sd and type(sd.threadIds) == "table" then
            search_ids = {}
            for si, sid in ipairs(sd.threadIds) do
                search_ids[tostring(sid)] = true
            end
        end
        local qlower = query:lower()
        local filtered = {}
        for fi, t in ipairs(thread_list) do
            local hit
            if search_ids then
                hit = search_ids[tostring(t.threadId or t.id or "")] == true
            else
                local hay = table.concat({
                    tostring(t.title or ""), tostring(t.projectName or ""),
                    tostring(t.model or ""), tostring(t.providerLabel or ""),
                    tostring(t.providerInstanceId or ""),
                    tostring(t._machineName or ""),
                }, " "):lower()
                hit = hay:find(qlower, 1, true) ~= nil
            end
            if hit or (t.group and t.group.name:lower():find(qlower, 1, true)) then
                filtered[#filtered + 1] = t
            end
        end
        thread_list = filtered
    end

    -- T3 sidebar structure: PINNED shelf, active threads (each chat shows
    -- its own project line + time/status, not grouped by project), then
    -- WORKING / SNOOZED / SETTLED shelves. Every shelf header is tappable
    -- to collapse/expand; SETTLED starts collapsed (T3 default).
    local pinned, active, working, snoozed, settled, archived_b = {}, {}, {}, {}, {}, {}
    local buckets = { pinned = pinned, active = active, working = working, snoozed = snoozed, settled = settled, archived = archived_b }
    local pinnedGroups = {}
    for _, t in ipairs(thread_list) do
        if t.group and t.section == "pinned" then pinnedGroups[t.group.id] = true end
    end
    local promoted = {}
    for bi, t in ipairs(thread_list) do
        local bucket = buckets[t.section or "active"] or active
        if t.group and (bucket == active or bucket == working) then
            bucket = pinnedGroups[t.group.id] and promoted or active
        end
        bucket[#bucket + 1] = t
    end
    if is_hub then
        for _, list in pairs(buckets) do
            if list ~= snoozed then
                table.sort(list, function(a, b)
                    local ao, bo = tonumber(a._machineOrder or 0), tonumber(b._machineOrder or 0)
                    if ao ~= bo then return ao < bo end
                    return (tonumber(a._machineIndex or 0) or 0) < (tonumber(b._machineIndex or 0) or 0)
                end)
            end
        end
    end
    for _, t in ipairs(promoted) do pinned[#pinned + 1] = t end
    -- T3 sorts the snoozed shelf by wake time (soonest first).
    table.sort(snoozed, function(a9, b9)
        return tostring(a9.snoozedUntil or "") < tostring(b9.snoozedUntil or "")
    end)

    local entries = {}
    local function add_shelf(name, list, flag_key, collapse_flag)
        if #list == 0 then
            return
        end
        entries[#entries + 1] = { kind = "section", label = name .. " (" .. #list .. ")", flag = collapse_flag }
        if collapse_flag and self[collapse_flag] then
            return
        end
        local shown = list
        local truncated = false
        local cap_n = (name == "Settled") and 10 or 6
        if collapse_flag and not self[flag_key] and #list > cap_n then
            shown = {}
            for i = 1, cap_n do
                shown[i] = list[i]
            end
            truncated = true
        end
        local totals = {}
        for _, t in ipairs(list) do
            if t.group then totals[t.group.id] = (totals[t.group.id] or 0) + 1 end
        end
        appendGroups(self, entries, shown, name:lower(), searching, totals)
        if truncated then
            entries[#entries + 1] = { kind = "more", label = _("Show all ") .. #list, flag = flag_key, expand = true }
        elseif self[flag_key] and #list > cap_n then
            entries[#entries + 1] = { kind = "more", label = _("Show fewer"), flag = flag_key, expand = false }
        end
    end

    -- Global waiting inbox: pending approvals/questions across all threads
    -- lead the list so a blocked agent is never invisible from the sidebar.
    if is_hub and data._waitingByMachine then
        for wi_m = 1, #self._machines do
            local wlist = data._waitingByMachine[wi_m]
            if wlist and #wlist > 0 and (not self._machineFilter or self._machineFilter == wi_m) then
                entries[#entries + 1] = { kind = "waiting", pendings = wlist,
                    machineIndex = wi_m, machineName = self._machines[wi_m].name }
            end
        end
    else
        local waiting_list = data.waiting or {}
        if #waiting_list > 0 then
            entries[#entries + 1] = { kind = "waiting", pendings = waiting_list }
        end
    end

    -- Pinned threads lead the list with no header (T3 shows the Pinned
    -- label only as a drag boundary, never in normal view).
    if #pinned > 0 then
        appendGroups(self, entries, pinned, "pinned", searching)
    end

    appendGroups(self, entries, active, "active", searching)

    if #working > 0 then
        entries[#entries + 1] = { kind = "section", label = "Working (" .. #working .. ")",
                                  flag = (not searching) and "_workingCollapsed" or nil }
        if searching or not self._workingCollapsed then
            appendGroups(self, entries, working, "working", searching)
        end
    end
    if #snoozed > 0 then
        entries[#entries + 1] = { kind = "section", label = "Snoozed (" .. #snoozed .. ")",
                                  flag = (not searching) and "_snoozedCollapsed" or nil }
        if searching or not self._snoozedCollapsed then
            appendGroups(self, entries, snoozed, "snoozed", searching)
        end
    end
    -- SETTLED starts minimized; tapping its header expands it. The init
    -- guard keeps a later manual expand (flag=nil) from being reset.
    if not self._settledCollapsedInit then
        self._settledCollapsed = true
        self._settledCollapsedInit = true
    end
    local settled_collapse = "_settledCollapsed"
    if searching then
        settled_collapse = nil
    end
    add_shelf("Settled", settled, "_settledExpanded", settled_collapse)

    -- ARCHIVED shelf (DB-sourced by the companion; CLI list omits archived
    -- threads). Collapsed by default like SETTLED; hold a row to Unarchive.
    if not searching then
        for ai5, at5 in ipairs(data.archived or {}) do
            if not (is_hub and self._machineFilter and at5._machineIndex ~= self._machineFilter) then
                archived_b[#archived_b + 1] = at5
            end
        end
        if is_hub then
            table.sort(archived_b, function(a, b)
                local ao, bo = tonumber(a._machineOrder or 0), tonumber(b._machineOrder or 0)
                if ao ~= bo then return ao < bo end
                return (tonumber(a._machineIndex or 0) or 0) < (tonumber(b._machineIndex or 0) or 0)
            end)
        end
        if not self._archivedCollapsedInit then
            self._archivedCollapsed = true
            self._archivedCollapsedInit = true
        end
        add_shelf("Archived", archived_b, "_archivedExpanded", "_archivedCollapsed")
    end

    if #entries == 0 then
        entries[#entries + 1] = { kind = "section", label = _("No threads") }
    end
    self._sidebarEntries = entries

    local function utc_epoch(y, m, d2, hh, mm, ss)
        -- Days-from-civil (Howard Hinnant): days since 1970-01-01 for a
        -- UTC date-time, so wall-clock display can use local os.date.
        local yy = (m <= 2) and (y - 1) or y
        local era = math.floor(yy / 400)
        local yoe = yy - era * 400
        local mp = (m + 9) % 12
        local doy = math.floor((153 * mp + 2) / 5) + d2 - 1
        local doe = yoe * 365 + math.floor(yoe / 4) + doy
        local doe2 = doe - math.floor(yoe / 100)
        local days = era * 146097 + doe2 - 719468
        return days * 86400 + hh * 3600 + mm * 60 + ss
    end
    -- Elapsed working time in coarse buckets ("Working 45s" / "Working 12m"):
    -- the bucket only changes every 15s (under a minute) then every minute,
    -- so the sidebar hash stays stable between display changes and the
    -- e-ink screen does not flash on every sync.
    local function working_elapsed_text(t)
        local waiting = t.waitingOnTask or t.waitingForInput
        local prefix = waiting and _("Waiting") or _("Working")
        local ws = waiting and t.waitingSince or (not waiting and t.workingSince)
        if ws == nil or ws == "" then
            return nil
        end
        local el = nil
        if type(ws) == "number" then
            el = os.time() - ws
        else
            local ys, mos, ds, hs, mis, ss = tostring(ws)
                :match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
            if ys then
                el = os.time() - utc_epoch(tonumber(ys), tonumber(mos), tonumber(ds),
                    tonumber(hs), tonumber(mis), tonumber(ss))
            end
        end
        if el == nil then
            return nil
        end
        if el < 0 then
            el = 0
        end
        if el < 60 then
            return prefix .. " " .. (math.floor(el / 15) * 15) .. "s"
        end
        if el < 3600 then
            return prefix .. " " .. math.floor(el / 60) .. "m"
        end
        return prefix .. " " .. math.floor(el / 3600) .. "h"
    end

    -- Hash-gate auto refreshes: if no visible field changed, keep the
    -- current screen (no e-ink flash) and just keep polling. Raw updatedAt
    -- and live activity text are deliberately excluded: both change every
    -- stream chunk and would force a re-render (flash) each poll cycle.
    -- Only the elapsed bucket needs to tick during active work.
    local hash_parts = {}
    for hi, e in ipairs(entries) do
        if e.kind == "thread" and e.t then
            local pi_parts = {}
            if type(e.t.providerIcons) == "table" then
                -- R19 QA (DeepSeek sidebar 2): hash the DISPLAYED tail
                -- (last 3, what providerIconWidgets renders), not the
                -- first 3 — [A,B,C,D] -> [A,B,C,E] changed on screen
                -- while the old hash stayed identical forever.
                local _nicons = #e.t.providerIcons
                for pi9 = math.max(1, _nicons - 2), _nicons do
                    pi_parts[#pi_parts + 1] = tostring(e.t.providerIcons[pi9])
                end
                if _nicons > 3 then
                    pi_parts[#pi_parts + 1] = "+" .. (_nicons - 3)
                end
            end
            -- Elapsed bucketed to MINUTES here (display keeps its 15s
            -- steps): a 15s bucket forced a full repaint every 15s
            -- while anything ran. ageLabel is excluded entirely: with
            -- ~350 threads some row crosses a minute boundary almost
            -- every poll, which flashed the whole list for no visible
            -- reason. Age labels refresh on the next genuine repaint.
            local elapsed_hash = working_elapsed_text(e.t) or ""
            local esec = elapsed_hash:match("^Working (%d+)s$")
            if esec then
                local en = tonumber(esec) or 0
                -- R19 QA (DeepSeek sidebar 6): keep the 15s display
                -- bucket in the hash under a minute. Bucketing to
                -- "<1m" froze "Working 0s" for a full minute while
                -- the 20s force-refetch was hash-gated away. 15s
                -- steps cost one repaint per 15s per running thread
                -- — the display granularity the UI already promises.
                elapsed_hash = "Working " .. en .. "s"
            end
            -- R19 QA: snooze countdown ("wakes 12m") is derived from
            -- os.time() at paint, but the hash held only the constant
            -- snoozedUntil — the countdown froze forever while the
            -- label said "Synced". Bucket the remaining minutes like
            -- the elapsed bucket so it ticks at display granularity.
            local wake_hash = ""
            local su_h = e.t.snoozedUntil
            if su_h ~= nil and su_h ~= "" then
                local su_epoch = nil
                if type(su_h) == "number" then
                    su_epoch = su_h
                else
                    local ys, mos, ds, hs, mis = tostring(su_h)
                        :match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+)")
                    if ys then
                        su_epoch = utc_epoch(tonumber(ys), tonumber(mos), tonumber(ds),
                            tonumber(hs), tonumber(mis), 0)
                    end
                end
                if su_epoch then
                    local delta = su_epoch - os.time()
                    if delta > 0 then
                        if delta < 3600 then
                            wake_hash = "wakes " .. math.ceil(delta / 60) .. "m"
                        elseif delta < 86400 then
                            wake_hash = "wakes " .. math.ceil(delta / 3600) .. "h"
                        else
                            wake_hash = "wakes " .. math.ceil(delta / 86400) .. "d"
                        end
                    end
                end
            end
            hash_parts[#hash_parts + 1] = table.concat({
                tostring(e.t.threadId or ""), tostring(e.t.title or ""),
                tostring(e.t.status or ""), tostring(e.t.sidebarState or ""), elapsed_hash, tostring(e.t.waitingOnTask or ""),
                tostring(e.t.waitingForInput or ""), tostring(e.t.waitingKind or ""),
                tostring(e.t.attention or ""), tostring(e.t.woke or ""), tostring(e.t.unread or ""),
                tostring(e.t.runningChildCount or ""),
                tostring(e.t.projectName or ""), tostring(e.t.projectInitials or ""),
                tostring(e.t.snoozedUntil or ""), wake_hash,
                -- R19 QA: model + provider are rendered on the row and
                -- settle/pin drive hold/swipe menu direction; include
                -- them so PC-side changes repaint instead of freezing.
                tostring(e.t.modelLabel or e.t.model or ""),
                tostring(e.t.providerLabel or ""),
                tostring(e.t._machineName or ""),
                tostring(e.t._machineIndex or ""),
                tostring(e.t.settled or ""), tostring(e.t.pinned or ""),
                table.concat(pi_parts, ","),
            }, "|")
        elseif e.kind == "group" then
            hash_parts[#hash_parts + 1] = "G:" .. e.key .. e.label .. e.badge .. tostring(e.collapsed) .. #e.members
            for _, member in ipairs(e.members) do
                hash_parts[#hash_parts + 1] = tostring(member._machineIndex) .. ":" .. member.threadId
            end
        elseif e.kind == "section" then
            hash_parts[#hash_parts + 1] = "S:" .. tostring(e.label or "")
        elseif e.kind == "more" then
            hash_parts[#hash_parts + 1] = "M:" .. tostring(e.label or "")
                .. "/" .. tostring(e.count or "")
        elseif e.kind == "waiting" then
            local wids = {}
            for wi3, wp in ipairs(e.pendings or {}) do
                wids[#wids + 1] = tostring(wp.requestId or "") .. "~"
                    .. trunc_cp(tostring(wp.title or ""), 40) .. "~"
                    .. trunc_cp(tostring(wp.prompt or ""), 60)
            end
            hash_parts[#hash_parts + 1] = "W:" .. table.concat(wids, ",")
        end
    end
    local entries_hash = layout_key() .. "|" .. table.concat(hash_parts, "\n")
    if auto and self._sidebarHash == entries_hash then
        self:_scheduleSidebarPoll(sync_gen, 0)
        return
    end
    -- Hill-climb R3: explicit paint-first opens of an unchanged list
    -- (same hash, same page/search/swipe state) reuse the on-screen
    -- sidebar widget instead of rebuilding ~30 rows (~200ms). The
    -- scheduled refresh behind still runs; only the rebuild skips.
    if explicit_pfirst and self._sidebarHash == entries_hash
        and self._sidebarWidget and self:_inStack(self._sidebarWidget)
        and self._sidebarPage == (self._sidebarPage or 1) then
        UIManager:forceRePaint()
        self:_scheduleSidebarPoll(sync_gen, 0)
        UIManager:scheduleIn(0.3, function()
            if self._sidebarWidget and self:_inStack(self._sidebarWidget) then
                self:showThreads(true)
            end
        end)
        return
    end
    -- R9 in-stack sidebar reuse (supersedes crashed R8): rowtap no
    -- longer closes the sidebar, so on Back/local-render with an
    -- unchanged visible hash the exact widget is still in the stack
    -- under the thread. Bringing it to front is ~0ms vs a ~200ms
    -- rebuild. Gates: paint-first or local render (Back path),
    -- same hash, no search query (search always rebuilds), page
    -- unchanged, and this call did not just clear swipe state
    -- (explicit opens do; Back does not).
    if (pfirst_cached or local_render) and self._sidebarHash == entries_hash
        and self._sidebarWidget and self:_inStack(self._sidebarWidget)
        and not (self._searchQuery and self._searchQuery ~= "")
        and self._sidebarPage == (self._sidebarPage or 1)
        and not swiped_cleared then
        UIManager:show(self._sidebarWidget, "full")
        self:_scheduleSidebarPoll(sync_gen, 0)
        UIManager:scheduleIn(0.3, function()
            if self._sidebarWidget and self:_inStack(self._sidebarWidget) then
                self:showThreads(true)
            end
        end)
        return
    end
    self._sidebarHash = entries_hash

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local frame_pad = 12
    local content_w = screen_w - frame_pad * 2
    -- The PW5 baseline is 1236 / 600 = 2.06. On larger displays the font grows even
    -- when the pixel constants do not, so reserve matching row heights.
    local scale = Screen:scaleBySize(100)
    local function grow(px)
        return math.max(px, math.ceil(px * scale / 206))
    end
    local bounded_rows = compact_layout() or scale > 206
    local BLOCK_H, BLOCK_TWO_LINE_H, SLIM_H, SECT_H, MORE_H, SWIPE_H =
        grow(188), grow(140), grow(76), grow(52), grow(56), grow(54)
    local function blockRowHeight(t)
        local machine_name = t and t._machineName
        if machine_name and machine_name ~= "" then
            return BLOCK_H
        end
        return BLOCK_TWO_LINE_H
    end

    -- R11 readability: glyph-measured truncation for one-line titles.
    -- Char-count caps (floor(w/18)) leave visible space unused on
    -- narrow-letter titles and overflow on wide-letter ones.
    -- Weighted units (same classes as estimate_wlines) approximate
    -- cfont 18pt widths; memoized per (width, text) like _bw_cache.
    local function trunc_w(s, width_px, size)
        s = tostring(s or "")
        if s == "" then return s end
        local key = width_px .. "|" .. (size or 18) .. "|" .. s
        local hit = _title_trunc_cache[key]
        if hit ~= nil then return hit end
        -- Fast path: short strings always fit (avg 10px/char at 18pt).
        local out = s
        if #s * 10 > width_px then
            -- Weighted walk: accumulate width units until the budget.
            -- Budget in "average char" units: width_px / per-char.
            local per_char = (size or 18) * 0.55
            local budget = math.floor(width_px / per_char) - 3 -- room for "..."
            local units = 0.0
            local i = 1
            local n = #s
            local cut = n
            while i <= n do
                local c = s:sub(i, i)
                local b = s:byte(i)
                local wu = 1.0
                if c == "m" or c == "M" then wu = 1.6
                elseif c == "w" or c == "W" then wu = 1.8
                elseif c == "i" or c == "l" or c == "j" or c == "I"
                    or c == " " or c == "." or c == "," or c == "'" then wu = 0.55
                elseif b >= 0x80 then wu = 1.0 end
                if units + wu > budget then
                    cut = i - 1
                    break
                end
                units = units + wu
                i = i + 1
                if b >= 0x80 then
                    while i <= n do
                        local nb = s:byte(i)
                        if nb and nb >= 0x80 and nb < 0xC0 then i = i + 1 else break end
                    end
                end
            end
            if cut < n then
                out = s:sub(1, cut) .. "..."
            end
        end
        if _title_trunc_cache[key] == nil
            and _title_trunc_n < 512 then
            _title_trunc_cache[key] = out
            _title_trunc_n = _title_trunc_n + 1
        end
        return out
    end

    -- T3/Lucide UI icons (exported from the T3 bundle by
    -- tests/extract_ui_icons.py): search, new, usage, refresh, chevrons, close.
    local function uiIcon(name, size)
        local path = self.path .. "/icons/ui-" .. name .. ".png"
        if not icon_exists(path) then
            path = self.path .. "/icons/generic.png"
        end
        return ImageWidget:new{ file = path, width = size, height = size }
    end

    -- Provider icon cluster for a thread row (T3 shows one icon per provider
    -- that ran in the chat, at the right end of the title line). Icons are
    -- grayscale PNGs from T3 Code and the ACP Registry.
    local function providerIconWidgets(t)
        local keys = t.providerIcons or {}
        if #keys == 0 then
            keys = { "generic" }
        end
        -- History first, current provider LAST (rightmost, like T3):
        -- when the cluster overflows, collapse the oldest into "+N"
        -- and always keep the latest provider visible.
        local widgets = {}
        local shown = 0
        local total_w = 0
        local start_i = 1
        if #keys > 3 then
            local extra = #keys - 3
            widgets[#widgets + 1] = tb("+" .. extra, 15, 44)
            total_w = total_w + 44
            start_i = extra + 1
        end
        for ki = start_i, #keys do
            if shown > 0 then
                widgets[#widgets + 1] = HorizontalSpan:new{ width = 6 }
                total_w = total_w + 6
            end
            widgets[#widgets + 1] = providerImage(self, keys[ki], 36)
            shown = shown + 1
            total_w = total_w + 36
        end
        return widgets, total_w
    end

    local sidebar_widget
    local function closeSidebar(plain)
        self._syncGen = (self._syncGen or 0) + 1
        if sidebar_widget then
            local old = sidebar_widget
            sidebar_widget = nil
            self._sidebarWidget = nil
            -- NOTE: do not keep `old` for reuse. UIManager:close
            -- frees the widget tree (TextBoxWidget._bb = nil); a
            -- freed widget crashes on re-show (device crash
            -- 2026-12-17, textboxwidget.lua:1277). R9 keeps the
            -- sidebar in the stack under threads instead.
            -- plain=true for same-screen swaps (paging/chevrons): the
            -- caller re-shows the sidebar in the same tick, so a
            -- "full" close would flash the underlying Home screen
            -- during the gap. The next show("full") is the one flash.
            if plain then
                UIManager:close(old)
            else
                UIManager:close(old, "full")
            end
        end
    end

    -- Right end of a chat's project line: status replaces the time
    -- (T3: dotted-circle "Working", "Woke"/wakes, waiting for input).
    -- T3 Code's sidebar glyphs, rendered from its bundled Lucide paths.
    local connection_labels = {
        connecting = _("Connecting"), reconnecting = _("Reconnecting"), offline = _("Offline"),
    }
    local function thread_right_status(t)
        if t.waitingForInput then
            if t.waitingKind == "user_input" then return _("Needs input"), "status-input" end
            if not t.waitingKind or t.waitingKind == "" or t.waitingKind == "waiting" then
                return working_elapsed_text(t) or _("Waiting"), "status-waiting"
            end
            return _("Approval"), "status-approval"
        end
        local state = t.sidebarState or t.status
        if state == "request" then return _("Request"), "status-request" end
        if connection_labels[state] then return connection_labels[state], "status-connection" end
        if t.waitingOnTask then return working_elapsed_text(t) or _("Waiting"), "status-waiting" end
        if state == "preparing" then return _("Setting up"), "status" end
        if state == "goal" then return _("Goal"), "status" end
        if t.status == "running" then return working_elapsed_text(t) or _("Working"), "status" end
        if t.status == "queued" then return _("Queued"), "status" end
        if state == "limited" then return _("Limited"), "status-failed" end
        if t.attention == "failed" then return _("Failed"), "status-failed" end
        if t.attention == "interrupted" then return _("Stopped") end
        -- Snoozed: relative wake label like T3 (now / 45m / 2h / 3d),
        -- never a bare clock time that reads wrong for indefinite.
        local su_epoch = nil
        if type(t.snoozedUntil) == "number" then
            su_epoch = t.snoozedUntil
        elseif t.snoozedUntil and #tostring(t.snoozedUntil) >= 16 then
            local ys, mos, ds, hs, mis = tostring(t.snoozedUntil)
                :match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+)")
            if ys then
                su_epoch = utc_epoch(tonumber(ys), tonumber(mos), tonumber(ds),
                    tonumber(hs), tonumber(mis), 0)
            end
        end
        if su_epoch and tostring(t.snoozedUntil):sub(1, 4) == "9999" then
            return "snoozed forever"
        end
        if su_epoch then
            local delta = su_epoch - os.time()
            if delta > 0 then
                if delta < 90 then
                    return "wakes now"
                elseif delta < 3600 then
                    return "wakes " .. math.ceil(delta / 60) .. "m"
                elseif delta < 86400 then
                    return "wakes " .. math.ceil(delta / 3600) .. "h"
                end
                return "wakes " .. math.ceil(delta / 86400) .. "d"
            end
        end
        if t.woke then
            return _("Woke"), "status-woke"
        end
        if t.unread and t.status == "completed" then
            return _("Done"), "status-done"
        end
        local age = t.ageLabel or ""
        if age ~= "" and age ~= "now" then
            return age .. " ago"
        end
        return age
    end

    local function bind_machine(t)
        if t and t._machineIndex and self._machineSessions then
            local ms = self._machineSessions[t._machineIndex]
            if ms and self._machines and self._machines[t._machineIndex] then
                ms:_loadConnection(self._machines[t._machineIndex])
                return ms
            end
        end
        return self
    end
    local function open_thread_row(t, close_list)
        self._swipedTid = nil
        local ms = bind_machine(t)
        if self._lastThreadWidgetClosed and self:_inStack(self._lastThreadWidgetClosed) then
            UIManager:close(self._lastThreadWidgetClosed)
        end
        self._lastThreadWidgetClosed = nil
        self._lastThreadWidgetClosedTid = nil
        self._activeThreadSession = (ms ~= self) and ms or nil
        if close_list then closeSidebar(true) end
        ms:showThread(t.threadId)
    end
    local function hold_thread_row(t)
        local ms = bind_machine(t)
        ms:showThreadActions(t, function() self:showThreads() end)
    end
    -- Swipe-left row actions (phone-style): dragging a row left reveals
    -- a compact action strip (Settle / Snooze / Archive); dragging
    -- right, or tapping the row, hides it again without acting.
    local function swipe_post(t, body)
        -- R20 cleanup: delegates to post_note; landing clears the
        -- swipe reveal and repaints the list (was an inline clone).
        local ms = bind_machine(t)
        ms:postActionNote(t.threadId or "", body, function()
            self._swipedTid = nil
            closeSidebar(true)
            self:showThreads()
        end)
    end
    local function swipe_snooze_menu(t)
        local smenu
        local function sitem(label, until_iso)
            return {
                text = label,
                callback = function()
                    UIManager:close(smenu, "full")
                    swipe_post(t, "action=snooze&snoozeUntil=" .. form_encode(until_iso))
                end,
            }
        end
        smenu = Menu:new{
            title = _("Snooze"),
            item_table = {
                sitem(_("Snooze 1 hour"), iso_after(3600)),
                sitem(_("Snooze until tonight"), iso_today_at(22)),
                sitem(_("Snooze until tomorrow"), iso_today_at(9)),
                sitem(_("Snooze indefinitely"), "9999-12-31T23:59:59Z"),
                { text = _("Cancel"), callback = function() UIManager:close(smenu, "full") end },
            },
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(smenu, "full")
    end
    local function swipe_strip(t)
        local btn_w = math.floor(content_w / 3)
        local function sbtn(label, on_tap)
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = btn_w, h = SWIPE_H },
                onTap = on_tap,
                FrameContainer:new{
                    background = Blitbuffer.COLOR_WHITE,
                    bordersize = 2,
                    padding = 6,
                    margin = 0,
                    radius = 0,
                    tb(label, 15, btn_w - 12, "center"),
                },
            }
        end
        local buttons
        if t.archived then
            buttons = {
                sbtn(_("Unarchive"), function() swipe_post(t, "action=unarchive") end),
                sbtn(_("Open"), function()
                    open_thread_row(t, true)
                end),
                sbtn(_("Close"), function()
                    self._swipedTid = nil
                    closeSidebar(true)
                    self:showThreads(nil, true)
                end),
            }
        else
            buttons = {
                sbtn(t.settled and _("Unsettle") or _("Settle"), function()
                    swipe_post(t, "action=" .. (t.settled and "unsettle" or "settle"))
                end),
                sbtn(t.snoozed and _("Wake now") or _("Snooze"), function()
                    if t.snoozed then
                        swipe_post(t, "action=wake")
                    else
                        swipe_snooze_menu(t)
                    end
                end),
                sbtn(_("Archive"), function() swipe_post(t, "action=archive") end),
            }
        end
        return HorizontalGroup:new(buttons)
    end
    local function row_on_swipe(t)
        return function(ges)
            local dir = ges and ges.direction or ""
            if dir == "west" or dir == "left" then
                if self._swipedTid ~= t.threadId then
                    self._swipedTid = t.threadId
                    closeSidebar(true)
                    self:showThreads(nil, true)
                end
                return true
            elseif dir == "east" or dir == "right" then
                if self._swipedTid == t.threadId then
                    self._swipedTid = nil
                    closeSidebar(true)
                    self:showThreads(nil, true)
                end
                return true
            end
            return false
        end
    end

    -- One chat block (T3 layout): small project line on top (boxed initials,
    -- project name, this chat's time/status at right), title line below
    -- with provider icon(s) at right. No divider inside the block; the
    -- tappable area is the whole block.
    local function threadBlock(t)
        local inset = t.group and grow(32) or 0
        local content_w = content_w - inset
        local tid = t.threadId
        local icon_widgets, icons_w = providerIconWidgets(t)
        local highlight = t.waitingForInput or (t.unread and t.status == "completed")
        local status_bold = highlight or t.status == "running" or t.status == "queued"
            or t.attention == "failed" or t.attention == "interrupted"
        local function status_widget(w)
            local label, icon = thread_right_status(t)
            local path = icon and self.path .. "/icons/ui-" .. icon .. ".png"
            if not path or not icon_exists(path) then
                return label_box(label, 15, w, status_bold, "right")
            end
            local size, gap = 36, 10
            local text = TextWidget:new{ text = label, face = Font:getFace("cfont", 15),
                bold = true, max_width = w - size - gap }
            return HorizontalGroup:new{
                align = "center",
                HorizontalSpan:new{ width = math.max(0, w - size - gap - text:getSize().w) },
                ImageWidget:new{ file = path, width = size, height = size },
                HorizontalSpan:new{ width = gap },
                text,
            }
        end
        local machine_name = t._machineName
        local has_machine = machine_name ~= nil and machine_name ~= ""
        local function row_title(w, text_override)
            local title_text = text_override or t.title or tid or "?"
            if bounded_rows then
                return fixed_line(title_text, 18, w, highlight)
            end
            return label_box(trunc_w(title_text, w, highlight and 20 or 18), 18, w, highlight)
        end
        -- T3 uses a slim single-line variant for snoozed/settled rows:
        -- title + right status + provider icons, no project line.
        if t.section == "snoozed" or t.section == "settled" or t.section == "archived" then
            local status_w = math.min(grow(250), math.floor(content_w * 0.3))
            local slim_w = content_w - 16 - 6 - status_w - icons_w
            local slim_title = t.title or tid or "?"
            if machine_name and machine_name ~= "" then
                slim_title = machine_name .. " · " .. slim_title
            end
            local slim_children = {
                row_title(slim_w, slim_title),
                status_widget(status_w),
            }
            if #icon_widgets > 0 then
                slim_children[#slim_children + 1] = HorizontalSpan:new{ width = 6 }
            end
            for _, iw in ipairs(icon_widgets) do
                slim_children[#slim_children + 1] = iw
            end
            local slim_content = FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 0,
                padding = 8,
                margin = 0,
                radius = 0,
                HorizontalGroup:new(slim_children),
            }
            local revealed = self._swipedTid == tid
            local slim_child = slim_content
            if revealed then
                slim_child = VerticalGroup:new{ slim_content, swipe_strip(t) }
            end
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w,
                                  h = SLIM_H + (revealed and SWIPE_H or 0) },
                onTap = function()
                    if self._swipedTid == tid then
                        self._swipedTid = nil
                        closeSidebar(true)
                        self:showThreads(nil, true)
                        return
                    end
                    -- R9 (device crash 2026-12-17): do NOT close the
                    -- sidebar. A closed widget tree is freed
                    -- (TextBoxWidget._bb nil) and cannot be re-shown;
                    -- leaving it in the stack under the thread lets
                    -- Back reuse it in place (~0ms, same proven
                    -- mechanism as thread-widget reuse). Poll tick
                    -- already pauses while top ~= sidebar. If the
                    -- thread fetch fails, the user lands back on the
                    -- list anyway (sidebar still on top).
                    open_thread_row(t, false)
                end,
                onHold = function()
                    hold_thread_row(t)
                end,
                onSwipe = row_on_swipe(t),
                inset > 0 and HorizontalGroup:new{ HorizontalSpan:new{ width = inset }, slim_child } or slim_child,
            }
        end
        local initials = t.projectInitials or ""
        -- TextWidget (not TextBoxWidget): single line, never wraps, so 2-char
        -- initials cannot spill out of the box.
        local icon_box = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 2,
            padding = 4,
            margin = 0,
            radius = 8,
            TextWidget:new{
                text = initials ~= "" and initials or " ",
                face = Font:getFace("cfont", 15),
            },
        }
        local proj_name = t.projectName or ""
        if proj_name == "" then
            proj_name = "No project"
        end
        if num(t.runningChildCount) > 0 then
            proj_name = trunc_cp(proj_name, 52) .. " · " .. num(t.runningChildCount) .. " sub running"
        end
        local right_w = math.min(grow(310), math.floor(content_w * 0.32))
        local title_w = content_w - 16
        if not has_machine and icons_w > 0 then
            title_w = title_w - icons_w - 6
        end
        local project_w = content_w - 76 - right_w
        local project
        if bounded_rows then
            project_w = content_w - 26 - icon_box:getSize().w - right_w
            project = fixed_line(proj_name, 15, project_w)
        else
            project = tb(trunc_w(proj_name, project_w, 15), 15, project_w)
        end
        -- T3 default row layout: project line on top, title below. A machine-
        -- tagged thread adds the bottom line with the machine label at left
        -- and provider icons at right. Without a machine label, an otherwise
        -- empty bottom line folds, so provider icons join the title line.
        local bottom_children = {}
        if has_machine then
            local label_w = content_w - 16 - icons_w - (icons_w > 0 and 8 or 0)
            if label_w < 24 then label_w = math.max(24, content_w - 16 - icons_w) end
            local icon_path = self.path .. "/icons/ui-machine.png"
            local icon_size = 26
            local text_w = label_w
            local parts = {}
            if icon_exists(icon_path) and label_w > icon_size + 40 then
                parts[#parts + 1] = ImageWidget:new{ file = icon_path, width = icon_size, height = icon_size }
                parts[#parts + 1] = HorizontalSpan:new{ width = 8 }
                text_w = label_w - icon_size - 8
            end
            parts[#parts + 1] = fixed_line(machine_name, 15, text_w)
            bottom_children[#bottom_children + 1] = HorizontalGroup:new(parts)
            if icons_w > 0 then
                bottom_children[#bottom_children + 1] = HorizontalSpan:new{ width = 8 }
                for _, iw in ipairs(icon_widgets) do
                    bottom_children[#bottom_children + 1] = iw
                end
            end
        end
        local title_children = { row_title(title_w) }
        if not has_machine and #icon_widgets > 0 then
            title_children[#title_children + 1] = HorizontalSpan:new{ width = 6 }
            for _, iw in ipairs(icon_widgets) do
                title_children[#title_children + 1] = iw
            end
        end
        local block_children = {
            HorizontalGroup:new{
                icon_box,
                HorizontalSpan:new{ width = 10 },
                project,
                status_widget(right_w),
            },
            VerticalSpan:new{ width = has_machine and 5 or 6 },
            HorizontalGroup:new(title_children),
        }
        if #bottom_children > 0 then
            block_children[#block_children + 1] = VerticalSpan:new{ width = 4 }
            block_children[#block_children + 1] = HorizontalGroup:new(bottom_children)
        end
        local content = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding = 8,
            margin = 0,
            radius = 0,
            VerticalGroup:new(block_children),
        }
        local revealed = self._swipedTid == tid
        local row_child = content
        if revealed then
            row_child = VerticalGroup:new{ content, swipe_strip(t) }
        end
        return SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w,
                              h = blockRowHeight(t) + (revealed and SWIPE_H or 0) },
            onTap = function()
                if self._swipedTid == tid then
                    self._swipedTid = nil
                    closeSidebar(true)
                    self:showThreads(nil, true)
                    return
                end
                -- R9: keep sidebar in stack under the thread (see
                -- slim row note). Back reuses it in place.
                open_thread_row(t, false)
            end,
            onHold = function()
                hold_thread_row(t)
            end,
            onSwipe = row_on_swipe(t),
            inset > 0 and HorizontalGroup:new{ HorizontalSpan:new{ width = inset }, row_child } or row_child,
        }
    end

    -- Shelf header; tappable (collapse/expand) when the entry carries a flag.
    -- Light gray fill so headers read as shelves, not as a chat's project line.
    -- R19 QA (0.93 scale trap, same class as the R16 bubble): gray()
    -- takes 0-255, so 0.93 painted near-black shelf headers.
    local section_bg = Blitbuffer.COLOR_WHITE
    pcall(function()
        section_bg = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE
    end)
    local function sectionRow(e)
        if e.kind == "group" then
            local count_w, arrow_w = grow(#e.badge > 4 and 310 or 130), grow(60)
            local title_w = content_w - count_w - arrow_w - 16
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = SECT_H },
                actionWidth = grow(84),
                onTap = function()
                    local toggles = searching and self._searchGroupToggles or self._groupToggles
                    toggles[e.key] = not toggles[e.key] or nil
                    if not searching then
                        local keys = {}
                        for key in pairs(toggles) do keys[#keys + 1] = key end
                        save_local_file(self._settingsDir .. self._storagePrefix .. "group-toggles.txt",
                            table.concat(keys, "\n"))
                    end
                    closeSidebar(true)
                    self:showThreads(nil, true)
                end,
                onHold = function() self:showGroupActions(e) end,
                FrameContainer:new{
                    bordersize = 0, padding = 8, margin = 0, radius = 0,
                    HorizontalGroup:new{
                        label_box(e.collapsed and "\226\128\186" or "\226\140\132", 18, arrow_w, true),
                        label_box(trunc_w(e.label, title_w, 17), 17, title_w, true),
                        label_box(e.badge .. "  ...", 15, count_w, false, "right"),
                    },
                },
            }
        end
        if e.flag then
            local toggle = self[e.flag] and "+" or "−"
            local content = FrameContainer:new{
                background = section_bg,
                bordersize = 0,
                padding = 8,
                margin = 0,
                radius = 0,
                HorizontalGroup:new{
                    tb(e.label, 15, content_w - 16 - 40, "left", nil, false, section_bg),
                    tb(toggle, 15, 40, "right", nil, false, section_bg),
                },
            }
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = SECT_H },
                onTap = function()
                    if self[e.flag] then
                        self[e.flag] = nil
                    else
                        self[e.flag] = true
                    end
                    if e.flag == "_settledCollapsed" and self._settledCollapsed then
                        self._settledExpanded = nil
                    end
                    closeSidebar(true)
                    self:showThreads(nil, true)
                end,
                content,
            }
        end
        return FrameContainer:new{
            background = section_bg,
            bordersize = 0,
            padding = 8,
            margin = 0,
            radius = 0,
            tb(e.label, 15, content_w - 16, "left", nil, false, section_bg),
        }
    end

    -- Global waiting inbox row: tap opens the cross-thread approvals flow.
    local function waitingRow(e)
        local label = _("Waiting") .. " (" .. #e.pendings .. ") - " .. _("tap to answer")
        if e.machineName then label = label .. " · " .. e.machineName end
        local content = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 2,
            padding = 8,
            margin = 0,
            radius = 0,
            tb(label, 15, content_w - 20),
        }
        return SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = MORE_H },
            onTap = function()
                local ws = self
                if e.machineIndex and self._machineSessions and self._machineSessions[e.machineIndex]
                    and self._machines and self._machines[e.machineIndex] then
                    ws = self._machineSessions[e.machineIndex]
                    ws:_loadConnection(self._machines[e.machineIndex])
                end
                closeSidebar(true)
                local pendings_copy = e.pendings
                ws:showApprovals("", pendings_copy, function()
                    self:showThreads()
                end)
            end,
            content,
        }
    end

    local function moreRow(e)
        local content = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding = 8,
            margin = 0,
            radius = 0,
            tb(e.label, 15, content_w - 16, "left", nil, false, section_bg),
        }
        return SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = MORE_H },
            onTap = function()
                -- R20 cleanup: the _folderExpanded branch was dead
                -- (nothing ever sets e.folder; the table was never
                -- initialized in init — a latent nil crash). Flag
                -- shelves (settled/archived) are the live path.
                if e.flag then
                    self[e.flag] = e.expand and true or nil
                end
                closeSidebar(true)
                self:showThreads(nil, true)
            end,
            content,
        }
    end

    -- Separator line between rows (T3 list dividers), 16px incl. padding.
    local SEP_H = 16
    local function separator()
        return VerticalGroup:new{
            VerticalSpan:new{ width = 7 },
            LineWidget:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 2 },
                background = Blitbuffer.COLOR_BLACK,
            },
            VerticalSpan:new{ width = 7 },
        }
    end
    local function entryHeight(e, with_sep)
        local sep = with_sep and SEP_H or 0
        if e.kind == "thread" then
            local extra = (e.t and self._swipedTid == e.t.threadId) and SWIPE_H or 0
            if e.t and (e.t.section == "snoozed" or e.t.section == "settled" or e.t.section == "archived") then
                return SLIM_H + extra + sep
            end
            return blockRowHeight(e.t) + extra + sep
        elseif e.kind == "more" then
            return MORE_H + sep
        elseif e.kind == "waiting" then
            return MORE_H
        end
        return SECT_H
    end

    local header_h = grow(128)
    -- Page label + two icon-button rows (64px each) + spans.
    local footer_h = grow(188)
    local avail = screen_h - frame_pad * 2 - header_h - footer_h
    local pages = {}
    local cur = {}
    local cur_h = 0
    for ei, e in ipairs(entries) do
        local nxt = entries[ei + 1]
        local sep_next = nxt ~= nil and nxt.kind ~= "section"
            and (e.kind == "thread" or e.kind == "more")
        local h = entryHeight(e, sep_next)
        -- Keep shelf headers (and waiting/more rows) with their first row:
        -- a header alone at a page bottom is a dead screenful.
        local keep_next = 0
        if (e.kind == "section" or e.kind == "more" or e.kind == "waiting"
            or (e.kind == "group" and not e.collapsed)) and nxt then
            keep_next = entryHeight(nxt, false)
            if nxt.kind == "group" and not nxt.collapsed and entries[ei + 2] then
                keep_next = keep_next + entryHeight(entries[ei + 2], false)
            end
        end
        if cur_h + h + keep_next > avail and #cur > 0 then
            pages[#pages + 1] = cur
            cur = {}
            cur_h = 0
        end
        cur[#cur + 1] = e
        cur_h = cur_h + h
    end
    if #cur > 0 or #pages == 0 then
        pages[#pages + 1] = cur
    end
    local page_idx = self._sidebarPage or 1
    if page_idx > #pages then
        page_idx = #pages
    end
    if page_idx < 1 then
        page_idx = 1
    end
    self._sidebarPage = page_idx

    local function renderSidebar()
        local _sb_t0 = self._sbProfNow and self._sbProfNow() or nil
        local function sb_prof(tag)
            if _sb_t0 then
                local n = self._sbProfNow()
                self:_atLog(string.format("PROF sb_%s ms=%.1f", tag, (n - _sb_t0) * 1000))
                _sb_t0 = n
            end
        end
        if self._sidebarWidget then
            local old = self._sidebarWidget
            self._sidebarWidget = nil
            UIManager:close(old, search_transition and "ui" or "full")
        end
        sb_prof("close_old")
        local widgets = {}
        local function searchRowWidget()
            local has_query = self._searchQuery ~= nil and self._searchQuery ~= ""
            local search_w = has_query and (content_w - 72) or content_w
            local label_text = has_query and ('"' .. self._searchQuery .. '"') or _("Search threads")
            local content = FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 0,
                padding = 6,
                margin = 0,
                radius = 0,
                HorizontalGroup:new{
                    uiIcon("search", 34),
                    HorizontalSpan:new{ width = 10 },
                    bounded_rows and fixed_line(label_text, 16, search_w - 60)
                        or tb(trunc_cp(label_text, 44), 16, search_w - 60),
                },
            }
            local row = SidebarRow:new{
                searchRow = true,
                buttonLabel = _("Search threads"),
                dimen = Geom:new{ x = 0, y = 0, w = search_w, h = grow(54) },
                onTap = function()
                    -- Leave the exact page underneath the modal for Cancel and Back.
                    self:showSearchInput()
                end,
                content,
            }
            if has_query then
                local clear_content = FrameContainer:new{
                    background = Blitbuffer.COLOR_WHITE,
                    bordersize = 0,
                    padding = 6,
                    margin = 0,
                    radius = 0,
                    uiIcon("close", 34),
                }
                local clear_row = SidebarRow:new{
                    searchRow = true,
                    dimen = Geom:new{ x = 0, y = 0, w = 66, h = grow(54) },
                    onTap = function()
                        self._searchQuery = nil
                        self._sidebarPage = 1
                        closeSidebar(true)
                        self:showThreads(nil, true)
                    end,
                    clear_content,
                }
                return HorizontalGroup:new{ row, HorizontalSpan:new{ width = 6 }, clear_row }
            end
            return row
        end
        -- R23: real T3 logo mark (black on transparent, user-supplied
        -- glyph extracted from the dark tile) instead of plain text.
        -- Same 22pt-line footprint as the old tb() title so header_h
        -- (128) still prices it exactly; text fallback if the icon
        -- file ever goes missing.
        local header_label = self._machineName
        if not header_label and is_hub then
            if self._machineFilter and self._machines and self._machines[self._machineFilter] then
                header_label = self._machines[self._machineFilter].name
            elseif self._machines and #self._machines == 1 then
                header_label = self._machines[1].name
            elseif self._machines and #self._machines > 1 then
                header_label = _("All machines")
            end
        end
        local logo_path = self.path .. "/icons/t3logo.png"
        local title_widget
        local sync_w = math.min(grow(340), math.floor(content_w * 0.4))
        if icon_exists(logo_path) then
            title_widget = HorizontalGroup:new{
                ImageWidget:new{ file = logo_path, width = 71, height = 44 },
                HorizontalSpan:new{ width = 8 },
                header_label and fixed_line(header_label, 22, content_w - sync_w - 80)
                    or tb(_("Kindle"), 22, content_w - sync_w - 80),
            }
        else
            title_widget = header_label and fixed_line(header_label, 22, content_w - sync_w)
                or tb(_("T3 Kindle"), 22, content_w - sync_w)
        end
        widgets[#widgets + 1] = HorizontalGroup:new{
            title_widget,
            tb(self._syncLabel or "", 13, sync_w, "right"),
        }
        widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
        widgets[#widgets + 1] = searchRowWidget()
        widgets[#widgets + 1] = VerticalSpan:new{ width = 8 }
        sb_prof("head")
        local choices = {}
        self._sidebarFirstThreadTap = nil
        for ei, e in ipairs(pages[page_idx]) do
            local w
            if e.kind == "thread" then
                w = threadBlock(e.t)
                if not self._sidebarFirstThreadTap then
                    self._sidebarFirstThreadTap = w.onTap
                end
            elseif e.kind == "more" then
                w = moreRow(e)
            elseif e.kind == "waiting" then
                w = waitingRow(e)
            else
                w = sectionRow(e)
            end
            widgets[#widgets + 1] = w
            if Device:hasDPad() and w.onTap then
                local text = e.t and (e.t.title or e.t.threadId) or e.label
                    or (e.kind == "waiting" and _("Waiting") or _("More"))
                choices[#choices + 1] = { text = text, callback = w.onTap }
            end
            sb_prof("row" .. ei)
            -- Divider only between chats (thread blocks), never inside one
            -- and not directly under a shelf header.
            local nxt = pages[page_idx][ei + 1]
            if nxt and nxt.kind ~= "section" and (e.kind == "thread" or e.kind == "more") then
                widgets[#widgets + 1] = separator()
            end
        end
        local used = header_h
        for ei, e in ipairs(pages[page_idx]) do
            local nxt_u = pages[page_idx][ei + 1]
            local sep_u = nxt_u ~= nil and nxt_u.kind ~= "section"
                and (e.kind == "thread" or e.kind == "more")
            used = used + entryHeight(e, sep_u)
        end
        local spacer = screen_h - frame_pad * 2 - used - footer_h
        if spacer < 8 then
            spacer = 8
        end
        widgets[#widgets + 1] = VerticalSpan:new{ width = spacer }
        widgets[#widgets + 1] = tb(_("Page ") .. page_idx .. _(" of ") .. #pages, 15, content_w, "center")
        local btn_w = math.floor(content_w / 3)
        local footer = {}
        local function footerButton(icon_name, label, callback)
            footer[icon_name] = callback
            local content = FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 0,
                padding = 6,
                margin = 0,
                radius = 0,
                HorizontalGroup:new{
                    uiIcon(icon_name, 40),
                    HorizontalSpan:new{ width = 8 },
                    tb(label, 16, btn_w - 68),
                },
            }
            return SidebarRow:new{
                buttonLabel = label,
                dimen = Geom:new{ x = 0, y = 0, w = btn_w, h = grow(64) },
                onTap = callback,
                content,
            }
        end
        widgets[#widgets + 1] = HorizontalGroup:new{
            footerButton("new", _("New"), function()
                closeSidebar(true)
                self:newThreadFlow()
            end),
            footerButton("usage", _("Usage"), function()
                if is_hub and self._machines and #self._machines > 1 then
                    local umenu
                    local uitems = {}
                    for index, entry in ipairs(self._machines) do
                        uitems[#uitems + 1] = { text = entry.name, callback = function()
                            UIManager:close(umenu, "full")
                            closeSidebar(true)
                            local ms = self:_machineSession(index)
                            ms:showUsage()
                        end }
                    end
                    uitems[#uitems + 1] = { text = _("Cancel"), callback = function()
                        UIManager:close(umenu)
                    end }
                    umenu = Menu:new{ title = _("Usage on machine"), item_table = uitems,
                        width = screen_w, height = screen_h }
                    UIManager:show(umenu, "full")
                else
                    closeSidebar(true)
                    self:showUsage()
                end
            end),
            footerButton("refresh", _("Refresh"), function()
                self._sidebarPage = 1
                -- Plain close + synchronous refetch: the old sidebar
                -- stays frozen on screen during the fetch instead of
                -- flashing Home, then one full paint lands the result.
                closeSidebar(true)
                self:showThreads()
            end),
        }
        widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
        widgets[#widgets + 1] = HorizontalGroup:new{
            footerButton("prev", _("Prev"), function()
                if page_idx > 1 then
                    self._sidebarPage = page_idx - 1
                    closeSidebar(true)
                    self:showThreads(nil, true)
                else
                    show_note(_("First page"))
                end
            end),
            footerButton("next", _("Next"), function()
                if page_idx < #pages then
                    self._sidebarPage = page_idx + 1
                    closeSidebar(true)
                    self:showThreads(nil, true)
                else
                    show_note(_("Last page"))
                end
            end),
            footerButton("close", _("Close"), function()
                -- Back keeps the last conversation behind the list for fast reuse.
                -- Closing the list must also dismiss that conversation.
                local buried = self._lastThreadWidgetClosed
                self._lastThreadWidgetClosed, self._lastThreadWidgetClosedTid = nil, nil
                if buried and self:_inStack(buried) then UIManager:close(buried) end
                closeSidebar()
            end),
        }

        sidebar_widget = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding = frame_pad,
            margin = 0,
            radius = 0,
            width = screen_w,
            height = screen_h,
            covers_fullscreen = true,
            VerticalGroup:new(widgets),
        }
        if Device:hasKeys() then
            sidebar_widget = InputContainer:new{
                dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
                covers_fullscreen = true, sidebar_widget,
            }
            bind_page_keys(sidebar_widget, footer.prev, footer.next, footer.close)
            if Device:hasDPad() then
                -- Use KOReader's focusable Menu for the current page. Custom
                -- gesture rows have no focus cursor on a five-way controller.
                sidebar_widget.key_events.T3Choose = { { "Press" } }
                sidebar_widget.onT3Choose = function()
                    local menu
                    local items = {}
                    local function add(label, action)
                        items[#items + 1] = { text = label, callback = function()
                            UIManager:close(menu)
                            action()
                        end }
                    end
                    for _, choice in ipairs(choices) do add(choice.text, choice.callback) end
                    add(_("Search threads"), function() self:showSearchInput() end)
                    add(_("New"), footer.new)
                    add(_("Refresh"), footer.refresh)
                    menu = Menu:new{ title = _("T3 Kindle"), item_table = items,
                        width = screen_w, height = screen_h }
                    UIManager:show(menu)
                    return true
                end
            end
        end
        self._sidebarWidget = sidebar_widget
        sb_prof("build")
        UIManager:show(sidebar_widget, search_transition and "ui" or "full")
        sb_prof("show")
    end

    local ok, merr = pcall(renderSidebar)
    if not ok then
        show_error("Sidebar error: " .. tostring(merr))
    else
        self:_scheduleSidebarPoll(sync_gen)
        if seeded or explicit_pfirst then
            -- Disk-seeded paint is up: refresh behind it right away.
            -- The auto path hash-gates the repaint and its gen bump
            -- supersedes the poll just scheduled.
            UIManager:scheduleIn(0.3, function()
                if self._sidebarWidget and self:_inStack(self._sidebarWidget) then
                    self:showThreads(true)
                end
            end)
        end
    end
end

-- Usage screen (T3 /usage, Tokens metric): per-provider token totals
-- with period windows (All/90/30/7/1 days, default 30 like T3), tapping a
-- provider drills into its per-model breakdown.
function AgentCompanion:showUsage(providerEntry)
    close_note()
    local metric = self._usageMetric or "tokens"
    local data, err
    local limit_rows = nil
    local usage_refresh_stale = false
    local usage_updating = false
    if providerEntry then
        data = { providers = { providerEntry } }
    elseif metric == "limits" then
        -- Plugin-side limits cache mirrors the server's 60s success
        -- TTL; unavailable-note payloads get a brief 15s negative
        -- cache so tab-switching stops re-running the 1-12s RPC.
        local lc = self._limitsCache
        local lc_usable = false
        if lc and lc.data then
            local lc_age = os.time() - (lc.at or 0)
            lc_usable = (lc.ok and lc_age < 60) or (not lc.ok and lc_age < 15)
        end
        if lc_usable then
            data = lc.data
        else
            local loading = InfoMessage:new{ text = _("Loading usage...") }
            UIManager:show(loading)
            UIManager:forceRePaint()
            data, err = http_json("GET", "/api/usage/limits", nil, 30)
            UIManager:close(loading)
            if data then
                self._limitsCache = { data = data, at = os.time(),
                                      ok = data.limits ~= nil }
            end
        end
        if not data then
            show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
            self:showThreads()
            return
        end
        limit_rows = data.limits or {}
        data = { providers = {}, totals = {}, note = data.note }
    else
        usage_disk_load(self)
        local usage_key = "u" .. tostring(self._usageDays or 30)
        self._usageDataCache = self._usageDataCache or {}
        local cache_ent = self._usageDataCache[usage_key]
        if cache_ent and type(cache_ent.data) == "table" then
            -- Paint from memory or disk immediately; refresh behind when
            -- the copy is older than the 10 minute freshness window.
            data = cache_ent.data
            if os.time() - (cache_ent.at or 0) >= 600 then
                usage_refresh_stale = true
            end
        end
        if not data then
            local loading = InfoMessage:new{ text = _("Loading usage...") }
            UIManager:show(loading)
            UIManager:forceRePaint()
            data, err = http_json("GET", "/api/usage?days=" .. tostring(self._usageDays or 30), nil, 60)
            UIManager:close(loading)
            if data then
                if data.updating and not (data.providers and #data.providers > 0) then
                    -- Server cold scan in flight: show progress, retry.
                    usage_updating = true
                else
                    self._usageDataCache[usage_key] = { data = data, at = os.time() }
                    self._usageUpdatingSince = nil
                    usage_disk_save(self)
                    -- Cap cached periods (full usage trees are session-heavy).
                    -- 5 covers every period the server offers (0/1/7/30/90),
                    -- so cycling periods never refetches.
                    local ncache = 0
                    for kk1 in pairs(self._usageDataCache) do ncache = ncache + 1 end
                    if ncache > 5 then
                        for kk2 in pairs(self._usageDataCache) do
                            if kk2 ~= usage_key then
                                self._usageDataCache[kk2] = nil
                                break
                            end
                        end
                    end
                end
            end
        end
        if not data then
            show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
            self:showThreads()
            return
        end
    end

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local frame_pad = 12
    local content_w = screen_w - frame_pad * 2
    local function truncU(s, maxc)
        s = tostring(s or "")
        if #s <= maxc then
            return s
        end
        local j = maxc - 3
        while j > 1 and (s:byte(j + 1) or 0) >= 0x80 and (s:byte(j + 1) or 0) < 0xC0 do
            j = j - 1
        end
        return s:sub(1, j) .. "..."
    end
    local function fmt_tokens(n)
        n = tonumber(n) or 0
        if n >= 1000000000 then
            return string.format("%.2fB", n / 1000000000)
        end
        if n >= 1000000 then
            return string.format("%.1fM", n / 1000000)
        end
        if n >= 1000 then
            return string.format("%.1fk", n / 1000)
        end
        return tostring(n)
    end
    local function fmt_cost(v)
        if v == nil then
            return "Unpriced"
        end
        v = tonumber(v) or 0
        if v >= 1000 then
            return "$" .. string.format("%.1fk", v / 1000)
        end
        return "$" .. string.format("%.2f", v)
    end
    local function provider_icon(key)
        return (providerImage(self, key, 36))
    end

    -- Forward declaration (chart_segment used by chart_widget below).
    local chart_segment = nil

    -- R12 T3-style usage chart (monochrome): T3 draws colored area
    -- curves per provider; e-ink has no color, so providers are
    -- distinguished by LINE PATTERN + FILL HATCH instead:
    --   pattern 0 (largest provider): solid line, diagonal hatch fill
    --   pattern 1: dashed line, cross hatch (sparser)
    --   pattern 2: dotted line, no fill
    --   pattern 3+: solid thin, sparse dots
    -- Bars are 4px-wide LineWidgets in a HorizontalGroup (same track
    -- technique as the Limits bars). Height budget ~230px. Series
    -- come from the server (seriesDay / seriesHour buckets).
    local function chart_widget(providers, metric, days, width_px)
        local use_hour = (days == 1)
        local key_idx = 2
        if metric == "cost" then key_idx = 3 end
        -- Build per-provider aligned series on a shared bucket axis.
        local axis = {}
        local axis_seen = {}
        local maxv = 0
        for _, pe in ipairs(providers) do
            local raw = use_hour and pe.seriesHour or pe.seriesDay
            if type(raw) == "table" then
                for _, row in ipairs(raw) do
                    local k = tostring(row[1] or "")
                    if k ~= "" and not axis_seen[k] then
                        axis_seen[k] = true
                        axis[#axis + 1] = k
                    end
                end
            end
        end
        table.sort(axis)
        if #axis == 0 then
            return nil
        end
        -- Downsample axis to fit the width (3px per bar + 1px gap).
        local target = math.max(8, math.floor(width_px / 4))
        local step = 1
        if #axis > target then
            step = math.ceil(#axis / target)
        end
        local xs = {}
        for xi = 1, #axis, step do
            local agg = {}
            for sj = 0, step - 1 do
                local kk = axis[xi + sj]
                if kk then agg[#agg + 1] = kk end
            end
            xs[#xs + 1] = agg
        end
        local plotted = {}
        -- R19 QA: maxv must be the largest STACKED column total, not
        -- the largest single-provider bucket. With the old scale,
        -- three providers peaking together rendered 200+200+100px
        -- inside a 200px plot — the chart blew its budget, shoved
        -- the Close button, and the "$X max" label lied.
        local stack_totals = {}
        for pi9, pe in ipairs(providers) do
            local raw = use_hour and pe.seriesHour or pe.seriesDay
            local byk = {}
            if type(raw) == "table" then
                for _, row in ipairs(raw) do
                    byk[tostring(row[1] or "")] = row[key_idx]
                end
            end
            local vals = {}
            for xi, agg in ipairs(xs) do
                local ssum = 0
                local any = false
                for _, kk in ipairs(agg) do
                    local vv = tonumber(byk[kk])
                    if vv then
                        ssum = ssum + vv
                        any = true
                    end
                end
                vals[xi] = any and ssum or 0
                stack_totals[xi] = (stack_totals[xi] or 0) + vals[xi]
            end
            plotted[#plotted + 1] = { vals = vals, pattern = (pi9 - 1) % 4 }
        end
        for _, tot in pairs(stack_totals) do
            if tot > maxv then maxv = tot end
        end
        if maxv <= 0 then
            return nil
        end
        local plot_h = 200
        local n = #xs
        -- Stretch bars to fill the full width (device-verified R12:
        -- fixed 3px bars + 1px gaps only spanned ~40% of content_w
        -- because HorizontalGroup sizes to its children). Compute
        -- the exact per-bar width so n*barw + (n-1)*gapw = width_px.
        local gapw = 2
        local barw = math.max(2, math.floor((width_px - (n - 1) * gapw) / math.max(1, n)))
        -- Absorb remainder into the last bar so the row is exact.
        local used_w = n * barw + (n - 1) * gapw
        local last_extra = width_px - used_w
        -- Per-column stacked rendering: for each x, draw each
        -- provider's segment from baseline with its pattern. Stacked
        -- (cumulative) reads clearly in monochrome and matches T3's
        -- area-overlap look without translucency.
        local cols_widgets = {}
        for xi = 1, n do
            local segs = {}
            local acc = 0
            for _, pl in ipairs(plotted) do
                local v = pl.vals[xi] or 0
                local hh = math.floor(v / maxv * plot_h + 0.5)
                if hh > 0 then
                    acc = acc + hh
                    segs[#segs + 1] = { h = hh, pat = pl.pattern, top = acc }
                end
            end
            local col_children = {}
            -- Top-down emission (VerticalGroup stacks top-first):
            -- empty space above the stack, then segments top->bottom.
            local total_h = acc
            if total_h < plot_h then
                col_children[#col_children + 1] = VerticalSpan:new{ width = plot_h - total_h }
            end
            local this_barw = barw + (xi == n and last_extra or 0)
            for si = #segs, 1, -1 do
                local sg = segs[si]
                col_children[#col_children + 1] = chart_segment(sg.pat, sg.h, this_barw)
            end
            cols_widgets[#cols_widgets + 1] = VerticalGroup:new(col_children)
            if xi < n then
                cols_widgets[#cols_widgets + 1] = HorizontalSpan:new{ width = gapw }
            end
        end
        local chart_h = VerticalGroup:new{
            HorizontalGroup:new(cols_widgets),
            LineWidget:new{
                dimen = Geom:new{ x = 0, y = 0, w = width_px, h = 2 },
                background = Blitbuffer.COLOR_BLACK,
            },
        }
        -- Axis labels: first / middle / last bucket, short form.
        local function axis_label(k)
            if use_hour then
                local hh = tonumber(k:sub(12, 13))
                if hh == nil then return k end
                local ap = hh >= 12 and "PM" or "AM"
                local h12 = hh % 12
                if h12 == 0 then h12 = 12 end
                return h12 .. " " .. ap
            end
            local months = { "JAN", "FEB", "MAR", "APR", "MAY", "JUN",
                             "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" }
            local mo = tonumber(k:sub(6, 7))
            local dy = tonumber(k:sub(9, 10))
            if mo and dy and months[mo] then
                return months[mo] .. " " .. dy
            end
            return k
        end
        local first_k = xs[1] and xs[1][1] or ""
        local mid_k = xs[math.floor(n / 2)] and xs[math.floor(n / 2)][1] or ""
        local last_agg = xs[n] or {}
        local last_k = last_agg[#last_agg] or ""
        local lw = math.floor(width_px / 3)
        local labels = HorizontalGroup:new{
            tb(axis_label(first_k), 13, lw),
            tb(axis_label(mid_k), 13, lw, "center"),
            tb(axis_label(last_k), 13, lw, "right"),
        }
        -- Peak callout + y-max label (T3 shows 6B/4B/2B gridlines).
        local function fmt_axis(v)
            if metric == "cost" then
                return "$" .. string.format("%.0f", v)
            end
            return fmt_tokens(v)
        end
        local head = HorizontalGroup:new{
            tb(fmt_axis(maxv) .. " max", 13, math.floor(width_px * 0.6)),
            tb(use_hour and _("Hourly") or _("Daily"), 13, math.floor(width_px * 0.4), "right"),
        }
        return VerticalGroup:new{
            head,
            VerticalSpan:new{ width = 4 },
            chart_h,
            VerticalSpan:new{ width = 2 },
            labels,
        }
    end

    -- One stacked segment with a monochrome pattern fill. Patterns:
    -- 0 solid black, 1 dashed (2px on/3px off rows), 2 light dots,
    -- 3 solid light gray. Height h, width w. Dashed/dotted segments
    -- are built from 1-2px LineWidget rows (segment heights are
    -- small; row count stays bounded by capping the period).
    chart_segment = function(pat, hgt, wdt)
        if hgt <= 0 then
            return VerticalSpan:new{ width = 0 }
        end
        if pat == 0 then
            return FrameContainer:new{
                background = Blitbuffer.COLOR_BLACK,
                bordersize = 0, padding = 0, margin = 0, radius = 0,
                VerticalGroup:new{
                    VerticalSpan:new{ width = math.max(1, hgt - 2) },
                    LineWidget:new{
                        dimen = Geom:new{ x = 0, y = 0, w = wdt, h = 1 },
                        background = Blitbuffer.COLOR_BLACK,
                    },
                    VerticalSpan:new{ width = 1 },
                },
            }
        elseif pat == 1 then
            -- R12b (device feedback): dashes at 2on/3off washed out.
            -- Dense hatch instead: 3px black rows / 1px white gaps
            -- (75% density) reads as clearly patterned, still
            -- distinct from solid.
            local rows = {}
            local left_h = hgt
            while left_h > 0 do
                local on_h = math.min(3, left_h)
                rows[#rows + 1] = LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = wdt, h = on_h },
                    background = Blitbuffer.COLOR_BLACK,
                }
                left_h = left_h - on_h
                if left_h > 0 then
                    rows[#rows + 1] = VerticalSpan:new{ width = 1 }
                    left_h = left_h - 1
                end
            end
            return VerticalGroup:new(rows)
        elseif pat == 2 then
            -- R12b: dotted gray was invisible on e-ink ("barely see
            -- Claude's"). Sparse hatch at 50% density, black rows:
            -- 2px black / 2px white. Clearly visible, still distinct
            -- from solid (0) and dense hatch (1).
            local rows = {}
            local left_h = hgt
            while left_h > 0 do
                local on_h = math.min(2, left_h)
                rows[#rows + 1] = LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = wdt, h = on_h },
                    background = Blitbuffer.COLOR_BLACK,
                }
                left_h = left_h - on_h
                if left_h > 0 then
                    local off_h = math.min(2, left_h)
                    rows[#rows + 1] = VerticalSpan:new{ width = off_h }
                    left_h = left_h - off_h
                end
            end
            return VerticalGroup:new(rows)
        else
            -- R12b: light-gray solid was also near-invisible. Use
            -- 33% density hatch (1px black / 2px white) so a 4th
            -- provider still reads.
            local rows = {}
            local left_h = hgt
            while left_h > 0 do
                rows[#rows + 1] = LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = wdt, h = 1 },
                    background = Blitbuffer.COLOR_BLACK,
                }
                left_h = left_h - 1
                if left_h > 0 then
                    local off_h = math.min(2, left_h)
                    rows[#rows + 1] = VerticalSpan:new{ width = off_h }
                    left_h = left_h - off_h
                end
            end
            return VerticalGroup:new(rows)
        end
    end

    local usage_widget
    local function closeUsage(plain)
        if usage_widget then
            local old = usage_widget
            usage_widget = nil
            self._usageWidget = nil
            -- plain for same-screen swaps: successor shows in this
            -- same tick, so a "full" close only flashed the screen
            -- beneath during the old 0.2s scheduled gap.
            if plain then
                UIManager:close(old)
            else
                UIManager:close(old, "full")
            end
        end
    end

    local days = self._usageDays or 30
    local period_label = days == 0 and _("all time") or (_("last ") .. days .. _(" days"))
    local widgets = {}
    local title = providerEntry and (_("Usage: ") .. tostring(providerEntry.label or providerEntry.provider or ""))
        or _("Usage - all providers")
    widgets[#widgets + 1] = tb(title, 22, content_w)
    widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
    local function metric_buttons(allow_limits)
        local btns = {}
        local choices = allow_limits and { "tokens", "cost", "limits" } or { "tokens", "cost" }
        for mi, mm in ipairs(choices) do
            local mlabel = mm == "tokens" and _("Tokens") or (mm == "cost" and _("Cost") or _("Limits"))
            if mm == metric then
                mlabel = "[" .. mlabel .. "]"
            end
            local mcopy = mm
            btns[#btns + 1] = {
                text = mlabel,
                callback = function()
                    self._usageMetric = mcopy
                    self._usagePage = 0
                    closeUsage(true)
                    self:showUsage(providerEntry)
                end,
            }
        end
        return ButtonTable:new{ width = content_w, buttons = { btns } }
    end
    if not providerEntry then
        widgets[#widgets + 1] = metric_buttons(true)
        widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
        if metric == "limits" then
            widgets[#widgets + 1] = tb(_("Limits") .. " · " .. _("provider accounts"), 15, content_w)
        elseif metric == "cost" then
            widgets[#widgets + 1] = tb(_("Cost") .. " · " .. period_label, 15, content_w)
        else
            widgets[#widgets + 1] = tb(_("Tokens") .. " · " .. period_label, 15, content_w)
        end
        widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
        if usage_updating then
            widgets[#widgets + 1] = tb(_("Updating usage - numbers appear in a moment..."), 15, content_w)
            widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
        end
        local show_totals = metric ~= "limits" and not usage_updating
        local totals = data.totals or {}
        if show_totals then
            -- R12 T3 layout: big total + sessions, per-provider rows,
            -- chart, totals strip, by-type bar, then breakdown.
            local big_val = metric == "cost" and fmt_cost(totals.costUsd)
                or fmt_tokens(totals.totalTokens)
            widgets[#widgets + 1] = tb(big_val, 28, content_w)
            widgets[#widgets + 1] = tb(tostring(totals.threads or 0) .. " sessions"
                .. ((metric == "cost" and totals.costUsd ~= nil) and " · API estimate" or ""), 15, content_w)
            widgets[#widgets + 1] = VerticalSpan:new{ width = 8 }
        end
        -- The detailed dashboard is a fixed, unpaged header. Reserve
        -- short screens for period controls and the paged breakdown.
        if show_totals and content_w >= 900 and not compact_layout() then
            -- Per-provider summary rows (pattern chip + name + share line + value).
            local grand_tot = metric == "cost" and (tonumber(totals.costUsd) or 0)
                or (tonumber(totals.totalTokens) or 0)
            for pi12, pe12 in ipairs(data.providers or {}) do
                local pv = metric == "cost" and tonumber(pe12.costUsd)
                    or tonumber(pe12.totalTokens)
                local share = (pv and grand_tot and grand_tot > 0)
                    and math.floor(100 * pv / grand_tot + 0.5) or 0
                local chip = chart_segment((pi12 - 1) % 4, 18, 22)
                local share_line = share .. "% of " .. (metric == "cost" and "cost" or "tokens")
                if metric == "cost" then
                    share_line = share_line .. " · " .. fmt_tokens(pe12.totalTokens) .. " tokens"
                else
                    share_line = share_line .. " · " .. fmt_cost(pe12.costUsd)
                end
                -- Width budget must sum to <= content_w exactly
                -- (HorizontalGroup does not clip; overflow paints
                -- off the right edge, device-verified R12).
                -- chip 22 + span 8 + [icon 36 + span 8 + label 430 +
                -- sessions right-aligned] + span 8 + value 150.
                -- R20-fix (device report): the label box was 210px at
                -- 18pt, so "Claude Code" wrapped to two lines and the
                -- sessions count drifted to the second line, breaking
                -- the chip/icon/name association. The row has ~570px
                -- of slack vs content_w (1212): give the label its
                -- full single line (430px fits "Claude Code" plus
                -- longer names with room), then let sessions sit
                -- right-aligned in the remaining middle space, on the
                -- SAME baseline as the name — one visual row per
                -- provider, value flush right.
                widgets[#widgets + 1] = HorizontalGroup:new{
                    chip,
                    HorizontalSpan:new{ width = 8 },
                    VerticalGroup:new{
                        HorizontalGroup:new{
                            provider_icon(pe12.icon or pe12.provider),
                            HorizontalSpan:new{ width = 8 },
                            tb(truncU(tostring(pe12.label or "?"), 30), 18, 430),
                            tb(tostring(pe12.threads or 0) .. " sessions", 13, 200, "right"),
                        },
                        VerticalSpan:new{ width = 2 },
                        tb(share_line, 13, 640),
                    },
                    HorizontalSpan:new{ width = 8 },
                    tb(metric == "cost" and fmt_cost(pe12.costUsd) or fmt_tokens(pv), 18, 150, "right"),
                }
                widgets[#widgets + 1] = VerticalSpan:new{ width = 8 }
            end
            -- Chart (patterned overlay, R12).
            local cw = chart_widget(data.providers or {}, metric, days, content_w)
            if cw then
                widgets[#widgets + 1] = cw
                widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
            end
            -- Totals strip (T3): processed / cached / uncached / output / savings.
            widgets[#widgets + 1] = tb(_("Totals"), 15, content_w)
            widgets[#widgets + 1] = VerticalSpan:new{ width = 4 }
            local unc_tot = math.max(0, (tonumber(totals.inputTokens) or 0)
                - (tonumber(totals.cachedInputTokens) or 0)
                - (tonumber(totals.cacheCreationTokens) or 0))
            local tot_cells = {
                { _("Processed tokens"), fmt_tokens(totals.totalTokens) },
                { _("Cached input"), fmt_tokens(totals.cachedInputTokens) },
                { _("Uncached input"), fmt_tokens(unc_tot) },
                { _("Output"), fmt_tokens(totals.outputTokens) },
                { _("Cache savings"), totals.cacheSavingsUsd ~= nil and fmt_cost(totals.cacheSavingsUsd) or "-" },
            }
            local cell_w = math.floor(content_w / #tot_cells)
            local tot_row = {}
            for ci, cell in ipairs(tot_cells) do
                tot_row[#tot_row + 1] = VerticalGroup:new{
                    tb(truncU(cell[1], 16), 13, cell_w),
                    VerticalSpan:new{ width = 2 },
                    tb(cell[2], 18, cell_w),
                }
            end
            widgets[#widgets + 1] = HorizontalGroup:new(tot_row)
            widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
            -- By-type stacked bar (R12): segments by share with gray levels.
            local bytype = totals.costByType
            if type(bytype) == "table" then
                widgets[#widgets + 1] = tb(metric == "cost" and _("Cost by type") or _("Tokens by type"), 15, content_w)
                widgets[#widgets + 1] = VerticalSpan:new{ width = 4 }
                local seg_defs
                if metric == "cost" then
                    seg_defs = {
                        { "input", 0 }, { "cacheRead", 1 }, { "cacheWrite", 2 },
                        { "output", 3 }, { "other", 3 },
                    }
                else
                    seg_defs = {
                        { "_uncached", 0 }, { "cachedInputTokens", 1 }, { "cacheCreationTokens", 2 },
                        { "outputTokens", 3 },
                    }
                end
                local seg_sum = 0
                local seg_vals = {}
                for si2, sd2 in ipairs(seg_defs) do
                    local sv
                    if sd2[1] == "_uncached" then
                        sv = unc_tot
                    else
                        sv = tonumber(bytype[sd2[1]] or totals[sd2[1]]) or 0
                    end
                    seg_vals[si2] = sv
                    seg_sum = seg_sum + sv
                end
                if seg_sum > 0 then
                    -- Exact-width bar: floor each segment, give the
                    -- remainder to the largest so the row sums to
                    -- content_w exactly (overflow paints off-edge).
                    local bar_children = {}
                    local raw_w = {}
                    local floor_sum = 0
                    local max_i = 1
                    for si4, sd4 in ipairs(seg_defs) do
                        raw_w[si4] = content_w * seg_vals[si4] / seg_sum
                        floor_sum = floor_sum + math.floor(raw_w[si4])
                        if seg_defs[si4] and seg_vals[si4] > seg_vals[max_i] then
                            max_i = si4
                        end
                    end
                    local remainder = content_w - floor_sum
                    for si3, sd3 in ipairs(seg_defs) do
                        local sw = math.floor(raw_w[si3])
                        if si3 == max_i then sw = sw + remainder end
                        if sw >= 2 then
                            bar_children[#bar_children + 1] = chart_segment(sd3[2], 16, sw)
                        end
                    end
                    widgets[#widgets + 1] = HorizontalGroup:new(bar_children)
                    widgets[#widgets + 1] = VerticalSpan:new{ width = 4 }
                    local legend_parts = {}
                    local legend_keys = metric == "cost"
                        and { { "input", _("Input") }, { "cacheRead", _("Cache read") },
                              { "cacheWrite", _("Cache write") }, { "output", _("Output") },
                              { "other", _("Other") } }
                        or { { "_uncached", _("Input") }, { "cachedInputTokens", _("Cache read") },
                             { "cacheCreationTokens", _("Cache write") },
                             { "outputTokens", _("Output") } }
                    for li2, lk in ipairs(legend_keys) do
                        local lv = (lk[1] == "_uncached") and unc_tot
                            or (tonumber(bytype[lk[1]] or totals[lk[1]]) or 0)
                        local ltxt = metric == "cost" and fmt_cost(lv) or fmt_tokens(lv)
                        legend_parts[#legend_parts + 1] = "■ " .. lk[2] .. " " .. ltxt
                    end
                    widgets[#widgets + 1] = tb(truncU(table.concat(legend_parts, "  "), 150), 13, content_w)
                    widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
                end
            end
            if num(totals.unpricedTokens) > 0 then
                widgets[#widgets + 1] = tb(fmt_tokens(totals.unpricedTokens) .. " tok unpriced · "
                    .. tostring(totals.turns or 0) .. " turns", 13, content_w)
                widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
            end
            widgets[#widgets + 1] = VerticalSpan:new{ width = 2 }
        end
        if show_totals then
            local period_buttons = {}
            for pi, pdays in ipairs({ 1, 7, 30, 90, 0 }) do
                local d = pdays
                local label = d == 0 and _("All") or (tostring(d) .. "d")
                if d == days then
                    label = "[" .. label .. "]"
                end
                period_buttons[#period_buttons + 1] = {
                    text = label,
                    callback = function()
                        self._usageDays = d
                        self._usagePage = 0
                        closeUsage(true)
                        self:showUsage()
                    end,
                }
            end
            widgets[#widgets + 1] = ButtonTable:new{ width = content_w, buttons = { period_buttons } }
            widgets[#widgets + 1] = VerticalSpan:new{ width = 12 }
        end
    else
        if metric == "cost" then
            widgets[#widgets + 1] = tb(_("Cost") .. " · " .. period_label .. " · "
                .. fmt_cost(providerEntry.costUsd) .. " · " .. fmt_tokens(providerEntry.totalTokens) .. " tok", 15, content_w)
        else
            widgets[#widgets + 1] = tb(_("Tokens") .. " · " .. period_label .. " · "
                .. fmt_tokens(providerEntry.totalTokens) .. " tok", 15, content_w)
        end
        widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
        widgets[#widgets + 1] = metric_buttons(false)
        widgets[#widgets + 1] = VerticalSpan:new{ width = 10 }
        local dperiod_buttons = {}
        for pi2, pdays2 in ipairs({ 1, 7, 30, 90, 0 }) do
            local d2 = pdays2
            local label2 = d2 == 0 and _("All") or (tostring(d2) .. "d")
            if d2 == days then
                label2 = "[" .. label2 .. "]"
            end
            dperiod_buttons[#dperiod_buttons + 1] = {
                text = label2,
                callback = function()
                    self._usageDays = d2
                    self._usagePage = 0
                    local prov_key = tostring(providerEntry.provider or "")
                    -- Cache first (same 600s rule as the top level):
                    -- a warm period needs no fetch and no loading paint.
                    local cent = self._usageDataCache
                        and self._usageDataCache["u" .. tostring(d2)]
                    if cent and os.time() - (cent.at or 0) < 600 then
                        local found_c = nil
                        for _, fe7 in ipairs(cent.data.providers or {}) do
                            if tostring(fe7.provider or "") == prov_key then
                                found_c = fe7
                            end
                        end
                        closeUsage(true)
                        -- R19 QA (drill-in blocker): NEVER fall back to
                        -- the previous window's entry. That rendered
                        -- 30d numbers under a "last 1 days" header.
                        -- Absent provider -> honest zero entry for the
                        -- NEW window.
                        if found_c then
                            self:showUsage(found_c)
                        else
                            local empty_e = {
                                provider = prov_key, label = providerEntry.label,
                                icon = providerEntry.icon, turns = 0, threads = 0,
                                inputTokens = 0, outputTokens = 0,
                                cachedInputTokens = 0, reasoningTokens = 0,
                                cacheCreationTokens = 0, totalTokens = 0,
                                costUsd = nil, unpricedTokens = 0,
                                seriesDay = {}, seriesHour = {}, models = {} }
                            self:showUsage(empty_e)
                        end
                        return
                    end
                    closeUsage(true)
                    do
                        local loading4 = InfoMessage:new{ text = _("Loading usage...") }
                        UIManager:show(loading4)
                        UIManager:forceRePaint()
                        local ddata, derr4 = http_json("GET", "/api/usage?days=" .. tostring(d2), nil, 60)
                        UIManager:close(loading4)
                        if not ddata then
                            local derr_msg = _("T3 Kindle: connection failed\n") .. tostring(derr4)
                            self:showUsage()
                            show_error(derr_msg)
                            return
                        end
                        self._usageDataCache = self._usageDataCache or {}
                        self._usageDataCache["u" .. tostring(d2)] = { data = ddata, at = os.time() }
                        local found = nil
                        for fi5, fe5 in ipairs(ddata.providers or {}) do
                            if tostring(fe5.provider or "") == prov_key then
                                found = fe5
                            end
                        end
                        -- R19 QA: same rule as the cache path above —
                        -- absent means an honest zero entry, never the
                        -- previous window's numbers under the new label.
                        if found then
                            self:showUsage(found)
                        else
                            local empty_e = {
                                provider = prov_key, label = providerEntry.label,
                                icon = providerEntry.icon, turns = 0, threads = 0,
                                inputTokens = 0, outputTokens = 0,
                                cachedInputTokens = 0, reasoningTokens = 0,
                                cacheCreationTokens = 0, totalTokens = 0,
                                costUsd = nil, unpricedTokens = 0,
                                seriesDay = {}, seriesHour = {}, models = {} }
                            self:showUsage(empty_e)
                        end
                    end
                end,
            }
        end
        widgets[#widgets + 1] = ButtonTable:new{ width = content_w, buttons = { dperiod_buttons } }
        widgets[#widgets + 1] = VerticalSpan:new{ width = 12 }
    end

    local rows = providerEntry and (providerEntry.models or {}) or (data.providers or {})
    if limit_rows then
        rows = limit_rows
    end
    local ROW_H2 = 140
    -- Measured layout budget: count real header heights and cap rows so
    -- the Close button can never be pushed off the fixed-height frame
    -- (wrapped labels/window lines and the "+N more" line included).
    local function widgets_height(list)
        local total = 0
        for _, w in ipairs(list) do
            total = total + measured_h(w, 50)
        end
        return total
    end
    local header_widgets_h = widgets_height(widgets)
    -- Header widgets are never mutated after this point (only
    -- appended to), so the final used_h reuses this total and
    -- measures only the appended suffix (R18, identical arithmetic).
    local header_count = #widgets
    local close_est = measured_h(ButtonTable:new{
        width = content_w,
        buttons = { { { text = _("Close"), callback = function() end } } },
    }, 64)
    -- Limits row builder (shared by the fit pass and the render loop
    -- so heights are measured once and widgets reused exactly).
    local function build_limits_row(entry)
        local label = tostring(entry.label or entry.provider or "?")
        local icon_key = entry.icon or entry.provider or "generic"
        local inner_w = content_w - 16
        local win_widgets = {}
        -- Layout must fit inner_w EXACTLY: HorizontalGroup sums child
        -- widths with no clipping, and FrameContainer adds
        -- (margin+bordersize)*2 + padding_left+padding_right on top
        -- of its content. A too-wide row paints past the right edge
        -- and loses its last cell (seen on device).
        local label_w = math.min(560, math.floor(inner_w * 0.5))
        local val_w = math.min(180, math.floor(inner_w * 0.21))
        local span_w = 8
        -- Track frame: bordersize 1, padding 0 -> +2 total.
        local bar_w = inner_w - label_w - val_w - span_w * 2 - 2
        for wi, w in ipairs(entry.windows or {}) do
            local used = num(w.usedPct)
            if used < 0 then used = 0 end
            if used > 100 then used = 100 end
            local left = 100 - used
            -- Filled = remaining. Black fill on white track with a
            -- thin border so 0% (empty) and 100% (full) both read.
            local fill_w = math.floor(bar_w * left / 100 + 0.5)
            local track_children = {}
            if fill_w > 0 then
                track_children[#track_children + 1] = LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = fill_w, h = 14 },
                    background = Blitbuffer.COLOR_BLACK,
                }
            end
            if fill_w < bar_w then
                track_children[#track_children + 1] = LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = bar_w - fill_w, h = 14 },
                    background = Blitbuffer.COLOR_WHITE,
                }
            end
            local track = FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 1,
                padding = 0,
                margin = 0,
                radius = 0,
                HorizontalGroup:new(track_children),
            }
            -- Label cell wide enough for "Weekly · resets Dec 20 12:00"
            -- on one line at size 15 (~19px/char -> 27 chars*19=513):
            -- Narrower screens let the measured row wrap the label.
            local left_label = tostring(w.label or "")
            if w.resetLabel and w.resetLabel ~= "" then
                left_label = left_label .. " · " .. tostring(w.resetLabel)
            end
            win_widgets[#win_widgets + 1] = HorizontalGroup:new{
                tb(truncU(left_label, 40), 15, label_w),
                HorizontalSpan:new{ width = span_w },
                track,
                HorizontalSpan:new{ width = span_w },
                tb(tostring(math.floor(left + 0.5)) .. "% left", 15, val_w, "right"),
            }
            if wi < #(entry.windows or {}) then
                win_widgets[#win_widgets + 1] = VerticalSpan:new{ width = 6 }
            end
        end
        if #win_widgets == 0 then
            win_widgets[#win_widgets + 1] = tb(tostring(entry.note or "Unavailable"), 15, inner_w)
        end
        local head_children = {
            VerticalGroup:new{
                HorizontalGroup:new{
                    provider_icon(icon_key),
                    HorizontalSpan:new{ width = 10 },
                    tb(truncU(label, 70), 18, content_w - 16 - 46),
                },
                VerticalSpan:new{ width = 6 },
            },
        }
        for _, ww in ipairs(win_widgets) do
            head_children[#head_children + 1] = ww
        end
        local content = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding = 8,
            margin = 0,
            radius = 0,
            VerticalGroup:new(head_children),
        }
        return content, measured_h(content, 190)
    end
    -- Fit pass (all rows): the old fixed estimate priced each row at
    -- ~2x its real height, leaving half the screen empty with a
    -- "+ N more" row even when everything fit (device, 2026-12-16).
    -- Measure each candidate row widget, accumulate real heights
    -- (header + rows + 16px separators + paging reserve + Close),
    -- and stop when the next row would overflow. Tokens/Cost rows
    -- keep their measured heights too; the 7-row cap stays.
    local row_est = ROW_H2 + 16
    local rows_avail = screen_h - frame_pad * 2 - header_widgets_h - close_est - 70
    local row_cap = math.floor(rows_avail / row_est)
    if row_cap > 7 then
        row_cap = 7
    end
    if row_cap < 1 then
        row_cap = 1
    end
    -- Limits rows: grow the cap with real measured heights (built
    -- once below via build_limits_row) so all fitting accounts show;
    -- the render loop reuses those exact widgets.
    local limits_prebuilt = {}
    if limit_rows then
        local budget = rows_avail
        local acc = 0
        local gcap = 0
        for gi = 1, #rows do
            local wbuilt, hbuilt = build_limits_row(rows[gi])
            limits_prebuilt[gi] = wbuilt
            local need = hbuilt + (gcap > 0 and 16 or 0)
            if acc + need <= budget then
                acc = acc + need
                gcap = gcap + 1
            else
                break
            end
        end
        if gcap > row_cap then
            row_cap = math.min(gcap, 7)
        end
        -- Reserve paging space only when rows genuinely remain.
        if #rows > row_cap then
            -- "+ N more" row (42px) accounted by keeping 70px buffer.
        end
    else
        -- Reserve one slot for the paging rows when more rows remain.
        if #rows > row_cap then
            row_cap = math.max(1, row_cap - 1)
        end
    end
    local usage_page = self._usagePage or 0
    local page_start = usage_page * row_cap + 1
    if page_start > #rows and #rows > 0 then
        usage_page = 0
        self._usagePage = 0
        page_start = 1
    end
    if usage_page > 0 then
        widgets[#widgets + 1] = SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 42 },
            onTap = function()
                self._usagePage = usage_page - 1
                closeUsage(true)
                self:showUsage(providerEntry)
            end,
            tb(_("Previous"), 15, content_w),
        }
        widgets[#widgets + 1] = VerticalSpan:new{ width = 6 }
    end
    local shown_rows = 0
    for ri = page_start, #rows do
        local entry = rows[ri]
        if shown_rows >= row_cap then
            break
        end
        local is_model = providerEntry ~= nil
        local label = is_model and _pretty_model_name(entry.model or "?") or tostring(entry.label or entry.provider or "?")
        local icon_key = is_model and "generic" or (entry.icon or entry.provider or "generic")
        local value_text
        local line2
        -- Limits rows get a dedicated builder below (bars per window);
        -- value_text stays empty there, line2 unused.
        if metric == "limits" and limit_rows then
            label = tostring(entry.label or entry.provider or "?")
            icon_key = entry.icon or entry.provider or "generic"
            value_text = ""
            line2 = ""
        elseif metric == "cost" then
            value_text = fmt_cost(entry.costUsd)
            if entry.costUsd ~= nil and num(entry.unpricedTokens) > 0 then
                value_text = value_text .. " · unpriced"
            end
            line2 = tostring(entry.turns or 0) .. " turns · " .. tostring(entry.threads or 0)
                .. " threads · " .. fmt_tokens(entry.totalTokens) .. " tok · last " .. tostring(entry.ageLabel or "")
        else
            value_text = fmt_tokens(entry.totalTokens) .. " tok"
            line2 = tostring(entry.turns or 0) .. " turns · " .. tostring(entry.threads or 0)
                .. " threads · in " .. fmt_tokens(entry.inputTokens) .. " · out " .. fmt_tokens(entry.outputTokens)
                .. " · last " .. tostring(entry.ageLabel or "")
        end
        -- R12 breakdown share: % of the metric total + mini bar under
        -- the label (T3's per-row underline bars). Only computed for
        -- the flat (non-providerEntry) model breakdown and provider
        -- rows pages where a totals denominator exists.
        local share_pct = nil
        if not limit_rows then
            local denom = metric == "cost" and tonumber((data.totals or {}).costUsd)
                or tonumber((data.totals or {}).totalTokens)
            local numer = metric == "cost" and tonumber(entry.costUsd)
                or tonumber(entry.totalTokens)
            if denom and numer and denom > 0 then
                share_pct = math.floor(1000 * numer / denom + 0.5) / 10
            end
        end
        local content
        if metric == "limits" and limit_rows then
            content = limits_prebuilt[ri] or build_limits_row(entry)
        else
            -- R12: label + share + value on line 1, share mini-bar
            -- under the label, detail line 2. Share bar width is
            -- % of the widest row on this page would need a pre-pass;
            -- use % of total capped at 100% (T3 underlines are share
            -- of the max row; total-share is the honest e-ink read).
            local share_bar_w = 0
            if share_pct then
                share_bar_w = math.max(0, math.min(200, math.floor(share_pct * 2 + 0.5)))
            end
            content = FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 0,
                padding = 8,
                margin = 0,
                radius = 0,
                VerticalGroup:new{
                    HorizontalGroup:new{
                        provider_icon(icon_key),
                        HorizontalSpan:new{ width = 10 },
                        VerticalGroup:new{
                            tb(truncU(label, 70), 18, content_w - 16 - 46 - 170 - 110),
                            VerticalSpan:new{ width = 2 },
                            share_bar_w > 0 and LineWidget:new{
                                dimen = Geom:new{ x = 0, y = 0, w = share_bar_w, h = 3 },
                                background = Blitbuffer.COLOR_BLACK,
                            } or VerticalSpan:new{ width = 3 },
                        },
                        tb(value_text, 15, 170, "right"),
                        share_pct ~= nil and tb(string.format("%.1f%%", share_pct), 15, 110, "right")
                            or HorizontalSpan:new{ width = 110 },
                    },
                    VerticalSpan:new{ width = 6 },
                    tb(truncU(line2, 110), 15, content_w - 16),
                },
            }
        end
        local row_widget
        if not is_model and not limit_rows then
            local entry_copy = entry
            row_widget = SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = ROW_H2 },
                onTap = function()
                    closeUsage(true)
                    self:showUsage(entry_copy)
                end,
                content,
            }
        else
            row_widget = content
        end
        widgets[#widgets + 1] = row_widget
        shown_rows = shown_rows + 1
        if ri < #rows and shown_rows < row_cap then
            widgets[#widgets + 1] = VerticalGroup:new{
                VerticalSpan:new{ width = 7 },
                LineWidget:new{
                    dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 2 },
                    background = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = 7 },
            }
        end
    end
    local rows_done = page_start + shown_rows - 1
    if #rows > rows_done then
        widgets[#widgets + 1] = SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 42 },
            onTap = function()
                self._usagePage = usage_page + 1
                closeUsage(true)
                self:showUsage(providerEntry)
            end,
            tb(_("+ ") .. (#rows - rows_done) .. _(" more"), 15, content_w),
        }
    end
    if #rows == 0 then
        if limit_rows then
            widgets[#widgets + 1] = tb(tostring(data.note or _("No limit sources available")), 15, content_w)
        elseif not usage_updating then
            widgets[#widgets + 1] = tb(_("No usage in this period"), 15, content_w)
        end
    end
    local close_btn = ButtonTable:new{
        width = content_w,
        buttons = { { {
            text = providerEntry and _("Back") or _("Close"),
            callback = function()
                closeUsage(true)
                if providerEntry then
                    self:showUsage()
                else
                    self:showThreads()
                end
            end,
        } } },
    }
    local suffix_h = 0
    for i = header_count + 1, #widgets do
        suffix_h = suffix_h + measured_h(widgets[i], 50)
    end
    local used_h = header_widgets_h + suffix_h + measured_h(close_btn, 64)
    local spacer = screen_h - frame_pad * 2 - used_h
    if spacer < 8 then
        spacer = 8
    end
    widgets[#widgets + 1] = VerticalSpan:new{ width = spacer }
    widgets[#widgets + 1] = close_btn
    usage_widget = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = frame_pad,
        margin = 0,
        radius = 0,
        width = screen_w,
        height = screen_h,
        covers_fullscreen = true,
        VerticalGroup:new(widgets),
    }
    self._usageWidget = usage_widget
    UIManager:show(usage_widget, "full")
    if usage_refresh_stale and not providerEntry and metric ~= "limits" then
        -- A stale memory/disk copy is already on screen: refresh behind
        -- it and repaint only if this exact Usage screen is still on top.
        UIManager:scheduleIn(0.4, function()
            if not usage_widget or self._usageWidget ~= usage_widget
                or not self:_inStack(usage_widget) or self:_topWidget() ~= usage_widget then
                return
            end
            local days_now = tostring(self._usageDays or 30)
            local nd = http_json("GET", "/api/usage?days=" .. days_now, nil, 60)
            if not (nd and not (nd.updating and not (nd.providers and #nd.providers > 0))) then
                return
            end
            self._usageDataCache = self._usageDataCache or {}
            self._usageDataCache["u" .. days_now] = { data = nd, at = os.time() }
            self._usageUpdatingSince = nil
            usage_disk_save(self)
            if usage_widget and self._usageWidget == usage_widget and self:_inStack(usage_widget)
                and self:_topWidget() == usage_widget then
                closeUsage(true)
                self:showUsage(providerEntry)
            end
        end)
    elseif usage_updating and not providerEntry then
        -- Server cold scan in flight: retry while the screen stays open
        -- (bounded so a broken server cannot loop forever).
        self._usageUpdatingSince = self._usageUpdatingSince or os.time()
        if os.time() - self._usageUpdatingSince < 15 then
            UIManager:scheduleIn(1.5, function()
                if usage_widget and self._usageWidget == usage_widget
                    and self:_inStack(usage_widget) and self:_topWidget() == usage_widget then
                    closeUsage(true)
                    self:showUsage(providerEntry)
                end
            end)
        end
    elseif not usage_updating then
        self._usageUpdatingSince = nil
    end
end

function AgentCompanion:showApprovals(tid, pendings, after)
    local function post_raw(path, body, fallback, req_tid)
        local loading = InfoMessage:new{ text = _("Sending...") }
        UIManager:show(loading)
        local resp, rerr = http_json("POST", "/api/t/" .. ((req_tid and req_tid ~= "") and req_tid or tid) .. path, body, 60)
        UIManager:close(loading)
        local msg, is_err = nil, false
        if resp and resp.ok == false then
            is_err = true
            msg = tostring(resp.note or fallback)
        elseif resp then
            msg = tostring(resp.note or fallback)
        else
            is_err = true
            msg = _("Send failed: ") .. tostring(rerr)
        end
        if after then
            after()
        end
        if is_err then
            show_error(msg)
        else
            show_note(msg)
        end
    end
    -- Cancel from any level returns via `after` (thread reopen from thread
    -- view, sidebar from the global Waiting entry) instead of dumping the
    -- user on the KOReader home screen when no screen is alive beneath.
    local function bail()
        if after then
            after()
        end
    end
    local function ask_custom(title, cb, on_cancel, allow_empty)
        local dialog
        local function do_submit_custom()
            -- Empty Enter/Send means "go back" for typed answers, so a
            -- stray Enter can't submit an empty answer. Callers whose
            -- empty submit is meaningful (Deny with reason: empty
            -- reason = plain deny) pass allow_empty and get cb("").
            local text = dialog_text_of(dialog)
            UIManager:close(dialog, "full")
            if text and text ~= "" then
                cb(text)
            elseif allow_empty then
                cb("")
            elseif on_cancel then
                on_cancel()
            end
        end
        dialog = MultiInputDialog:new{
            title = title,
            fields = {
                {
                    text = "",
                    hint = _("Type your answer"),
                    label = _("Answer"),
                },
            },
            buttons = {
                {
                    {
                        text = _("Cancel"),
                        id = "close",
                        callback = function()
                            UIManager:close(dialog, "full")
                            if on_cancel then
                                on_cancel()
                            end
                        end,
                    },
                    {
                        text = _("Send"),
                        callback = do_submit_custom,
                    },
                },
            },
            enter_callback = do_submit_custom,
        }
        UIManager:show(dialog)
        pcall(function()
            dialog:onShowKeyboard()
        end)
    end
    local ask_question
    local function finish_answers(req, answers)
        if next(answers) == nil then
            show_error(_("No answers given - the request is still pending. Use Dismiss to clear it."))
            if after then
                after()
            end
            return
        end
        local function submit_now()
            local body = "requestId=" .. form_encode(req.requestId or "")
                .. "&answersJson=" .. form_encode(json.encode(answers))
            post_raw("/answer", body, "Answers sent", req.threadId)
        end
        local n_questions = #(req.questions or {})
        local n_answered = 0
        for _aqk in pairs(answers) do
            n_answered = n_answered + 1
        end
        if n_questions > n_answered then
            local cmenu3
            local okc3, merrc3 = pcall(function()
                cmenu3 = Menu:new{
                    title = _("Submit with ") .. tostring(n_questions - n_answered)
                        .. _(" unanswered question(s)?"),
                    item_table = {
                        { text = _("Submit answers"), callback = function()
                            UIManager:close(cmenu3, "full")
                            submit_now()
                        end },
                        { text = _("Back to questions"), callback = function()
                            UIManager:close(cmenu3)
                            ask_question(req, 1, answers, {})
                        end },
                    },
                    width = Screen:getWidth(),
                    height = Screen:getHeight(),
                }
                UIManager:show(cmenu3, "full")
            end)
            if not okc3 then
                show_error("Menu error: " .. tostring(merrc3))
                submit_now()
            end
            return
        end
        submit_now()
    end
    ask_question = function(req, qi, answers, selected)
        local questions = req.questions or {}
        if qi > #questions then
            finish_answers(req, answers)
            return
        end
        local q = questions[qi]
        if not q then
            finish_answers(req, answers)
            return
        end
        local qid = tostring(q.id or ("q" .. qi))
        local title = "Q" .. tostring(qi) .. "/" .. tostring(#questions) .. ": "
            .. trunc_cp(q.question or q.header or "Question", 160)
        local menu
        local items = {}
        selected = selected or {}
        for oi, opt in ipairs(q.options or {}) do
            local opt_value = tostring(opt.value or opt.label or "")
            local opt_label = tostring(opt.label or opt_value)
            if q.multiSelect then
                local prefix = selected[opt_value] and "[x] " or "[ ] "
                items[#items + 1] = {
                    text = prefix .. trunc_cp(opt_label, 90),
                    callback = function()
                        selected[opt_value] = not selected[opt_value]
                        UIManager:close(menu)
                        ask_question(req, qi, answers, selected)
                    end,
                }
            else
                items[#items + 1] = {
                    text = trunc_cp(opt_label, 90),
                    callback = function()
                        answers[qid] = opt_value
                        UIManager:close(menu)
                        ask_question(req, qi + 1, answers, {})
                    end,
                }
            end
        end
        if q.multiSelect then
            items[#items + 1] = {
                text = _("Done"),
                callback = function()
                    local vals = {}
                    for oi2, opt2 in ipairs(q.options or {}) do
                        local v2 = tostring(opt2.value or opt2.label or "")
                        if selected[v2] then
                            vals[#vals + 1] = v2
                        end
                    end
                    if #vals > 0 then
                        answers[qid] = vals
                    end
                    UIManager:close(menu)
                    ask_question(req, qi + 1, answers, {})
                end,
            }
        end
        items[#items + 1] = {
            text = _("Type answer"),
            callback = function()
                -- Dialog open: keep the "full" close (partial close
                -- ghosts the menu around the dialog), drop the gap.
                UIManager:close(menu, "full")
                local ntitle = trunc_cp(q.question or q.header or "Answer", 160)
                ask_custom(ntitle, function(text)
                    if q.multiSelect then
                        answers[qid] = { text }
                    else
                        answers[qid] = text
                    end
                    ask_question(req, qi + 1, answers, {})
                end, function()
                    ask_question(req, qi, answers, selected)
                end)
            end,
        }
        items[#items + 1] = {
            text = _("Skip"),
            callback = function()
                UIManager:close(menu)
                ask_question(req, qi + 1, answers, {})
            end,
        }
        items[#items + 1] = {
            text = _("Cancel"),
            callback = function()
                UIManager:close(menu, "full")
                show_note(_("Answers discarded - request still pending"))
                bail()
            end,
        }
        local ok, merr = pcall(function()
            menu = Menu:new{
                title = title,
                item_table = items,
                width = Screen:getWidth(),
                height = Screen:getHeight(),
            }
            UIManager:show(menu, "full")
        end)
        if not ok then
            show_error("Menu error: " .. tostring(merr))
        end
    end
    local function open_request(req)
        local menu
        local items = {}
        if req.kind == "question" then
            if #(req.questions or {}) > 0 then
            items[#items + 1] = {
                text = _("Answer questions"),
                callback = function()
                    UIManager:close(menu)
                    ask_question(req, 1, {}, {})
                end,
            }
            end
            items[#items + 1] = {
                text = _("Dismiss question"),
                callback = function()
                    UIManager:close(menu)
                    local dmenu
                    local okd, merrd = pcall(function()
                        dmenu = Menu:new{
                            title = _("Dismiss this question without answering?"),
                            item_table = {
                                { text = _("Dismiss question"), callback = function()
                                    UIManager:close(dmenu, "full")
                                    local body = "requestId=" .. form_encode(req.requestId or "") .. "&dismiss=1"
                                    post_raw("/answer", body, "Question dismissed", req.threadId)
                                end },
                                { text = _("Cancel"), callback = function()
                                    UIManager:close(dmenu)
                                    open_request(req)
                                end },
                            },
                            width = Screen:getWidth(),
                            height = Screen:getHeight(),
                        }
                        UIManager:show(dmenu, "full")
                    end)
                    if not okd then
                        show_error("Menu error: " .. tostring(merrd))
                    end
                end,
            }
        else
            local decisions = {
                { text = _("Approve"), value = "accept" },
                { text = _("Allow this session"), value = "acceptForSession" },
                { text = _("Allow always"), value = "acceptAlways" },
                { text = _("Deny"), value = "decline" },
                { text = _("Cancel request"), value = "cancel" },
            }
            for di, dec in ipairs(decisions) do
                local dvalue = dec.value
                local dlabel = dec.text
                items[#items + 1] = {
                    text = dlabel,
                    callback = function()
                        UIManager:close(menu, "full")
                        local body = "requestId=" .. form_encode(req.requestId or "")
                            .. "&decision=" .. form_encode(dvalue)
                        post_raw("/approval", body, "Decision sent", req.threadId)
                    end,
                }
            end
            items[#items + 1] = {
                text = _("Deny with reason..."),
                callback = function()
                    -- Dialog open: keep "full" close, drop the gap.
                    UIManager:close(menu, "full")
                    ask_custom(_("Why deny? (optional reason)"), function(text)
                        local body = "requestId=" .. form_encode(req.requestId or "")
                            .. "&decision=decline"
                        if text and text ~= "" then
                            body = body .. "&feedback=" .. form_encode(text:sub(1, 500))
                        end
                        post_raw("/approval", body, "Decision sent", req.threadId)
                    end, function()
                        open_request(req)
                    end, true)
                end,
            }
            local prompt_text = tostring(req.prompt or req.title or "")
            if prompt_text ~= "" then
                items[#items + 1] = {
                    text = _("Prompt: ") .. trunc_cp(prompt_text, 80),
                    callback = function()
                        show_error(trunc_cp(prompt_text, 2000))
                    end,
                }
            end
        end
        items[#items + 1] = {
            text = _("Cancel"),
            callback = function()
                UIManager:close(menu, "full")
                bail()
            end,
        }
        local mtitle = req.kind == "question" and _("Question") or _("Approval needed")
        if req.kind ~= "question" then
            local _psnip = tostring(req.prompt or req.title or "")
            if _psnip ~= "" then
                mtitle = mtitle .. ": " .. trunc_cp(_psnip, 60)
            end
        end
        local ok, merr = pcall(function()
            menu = Menu:new{
                title = mtitle,
                item_table = items,
                width = Screen:getWidth(),
                height = Screen:getHeight(),
            }
            UIManager:show(menu, "full")
        end)
        if not ok then
            show_error("Menu error: " .. tostring(merr))
        end
    end
    local menu
    local items = {}
    for ri, req in ipairs(pendings or {}) do
        local label
        if req.kind == "question" then
            local first_q = (req.questions or {})[1] or {}
            label = _("Question: ") .. trunc_cp(first_q.question or first_q.header or req.title or "", 90)
        else
            label = _("Approval: ") .. trunc_cp(req.prompt or req.title or "", 90)
        end
        if req.threadTitle and req.threadTitle ~= "" then
            label = trunc_cp(req.threadTitle, 40) .. " - " .. label
        end
        local req_copy = req
        items[#items + 1] = {
            text = label,
            callback = function()
                UIManager:close(menu)
                open_request(req_copy)
            end,
        }
    end
    if #items == 0 then
        show_error(_("No pending requests. Tap Reload to refresh."))
        return
    end
    items[#items + 1] = {
        text = _("Close"),
        callback = function()
            UIManager:close(menu, "full")
            bail()
        end,
    }
    local ok, merr = pcall(function()
        menu = Menu:new{
            title = _("Pending requests"),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not ok then
        show_error("Menu error: " .. tostring(merr))
    end
end

function AgentCompanion:previewFile(tid, path, render, width, page, view, replace)
    local function load_page(number)
        return http_json("GET", "/api/file?thread=" .. form_encode(tid)
            .. "&path=" .. form_encode(path) .. "&page=" .. number .. "&view=" .. (view or "website"), nil, 12)
    end
    local function unavailable(message)
        UIManager:show(InfoMessage:new{ modal=true, text=message or _("Companion offline.") })
    end
    local data, err = load_page(page or 1)
    if data and replace then replace() end
    if not data then
        data = { name=_("File unavailable"), kind="error", text=err or _("Companion offline.") }
    end
    local function decode(encoded)
        local ok, image = pcall(function()
            local bytes = require("mime").unb64(encoded)
            return require("ui/renderimage"):renderImageData(bytes, #bytes, false)
        end)
        if ok then return image end
    end
    if data.kind == "website" then
        local CenterContainer = require("ui/widget/container/centercontainer")
        local dialog
        local function close_site()
            if dialog then UIManager:close(dialog); dialog = nil end
            return true
        end
        local function show_site(current)
            local image = decode(current.image)
            if not image then return unavailable(_("Cannot decode page.")) end
            local number, total = current.page, current.pages
            local function go(n)
                if n < 1 or n > total or n == number then return true end
                local next_page, failure = load_page(n)
                if not next_page or next_page.kind ~= "website" then
                    return unavailable(failure or _("Website page unavailable. Try Reader."))
                end
                show_site(next_page)
                return true
            end
            local function zoom()
                local copy = decode(current.image)
                if not copy then return unavailable(_("Cannot decode page.")) end
                UIManager:show(require("ui/widget/imageviewer"):new{
                    image=copy, title_text=current.name, modal=true, fullscreen=true,
                    with_title_bar=true, buttons_visible=true })
            end
            local title = single_line(_("Website") .. "   " .. number .. " / " .. total
                .. "    " .. current.name, 18, width, true)
            local controls = ButtonTable:new{width=width, buttons={{
                {text=_("Back"), callback=close_site},
                {text=_("Reader"), callback=function()
                    self:previewFile(tid, path, render, width, 1, "reader", close_site)
                end},
                {text=_("Zoom"), callback=zoom},
                {text=_("Prev"), enabled=number>1, callback=function() go(number-1) end},
                {text=_("Next"), enabled=number<total, callback=function() go(number+1) end},
            }}}
            local height = Screen:getHeight()-40-measured_h(title,60)-measured_h(controls,100)
            local w = math.min(width, math.floor(height * 5 / 6))
            local h = math.floor(w * 6 / 5)
            local rect = Geom:new{x=0,y=0,w=w,h=h}
            local canvas = InputContainer:new{
                dimen=rect, ges_events={
                    SiteTap={GestureRange:new{ges="tap",range=rect}},
                    SiteSwipe={GestureRange:new{ges="swipe",range=rect}},
                },
                ImageWidget:new{image=image, image_disposable=true, width=w, height=h},
            }
            local owner = self
            function canvas:onSiteTap(_, ges)
                local x, y = (ges.pos.x-self.dimen.x)/w, (ges.pos.y-self.dimen.y)/h
                for _, link in ipairs(current.links or {}) do
                    if x >= link.x and x <= link.x+link.w and y >= link.y and y <= link.y+link.h then
                        if link.page then return go(link.page) end
                        if link.path then
                            owner:previewFile(tid, link.path, render, width)
                        end
                        return true
                    end
                end
                return true
            end
            function canvas:onSiteSwipe(_, ges)
                local d = ges.direction
                if d=="west" or d=="north" then return go(number+1) end
                if d=="east" or d=="south" then return go(number-1) end
                return true
            end
            close_site()
            dialog = InputContainer:new{covers_fullscreen=true, modal=true,
                onBack=close_site, onClose=close_site,
                FrameContainer:new{background=Blitbuffer.COLOR_WHITE, padding=12, bordersize=0,
                    margin=0, width=Screen:getWidth(), height=Screen:getHeight(),
                    VerticalGroup:new{align="center", title, VerticalSpan:new{width=8},
                        CenterContainer:new{dimen=Geom:new{w=width,h=height}, canvas}, controls}}}
            UIManager:show(dialog, "full")
        end
        show_site(data)
        return
    end
    if data.image then
        local image = decode(data.image)
        if not image then return unavailable(_("Cannot decode image.")) end
        local pages = tonumber(data.pages) or 1
        local source = image
        if pages > 1 then source = { image, image_disposable=true } end
        local viewer = require("ui/widget/imageviewer"):new{ image=source, title_text=data.name,
            images_list_nb=pages, images_keep_pan_and_zoom=false,
            modal=true, fullscreen=true, with_title_bar=true, buttons_visible=true }
        if pages > 1 then
            -- Fetch before switching so a failed page leaves the current buffer intact.
            local switch = viewer.switchToImageNum
            source[1] = nil
            function viewer:switchToImageNum(number)
                local result, failure = load_page(number)
                if not result then return unavailable(failure) end
                source[number] = decode(result.image)
                if not source[number] then return unavailable(_("Cannot decode page.")) end
                switch(self, number)
                source[number] = nil
            end
        end
        UIManager:show(viewer)
        return
    end
    if data.kind == "html" and data.html and data.html ~= "" then
        local dialog, html
        local function close_html()
            UIManager:close(dialog)
            return true
        end
        local title = single_line((data.fallback and _("Website unavailable. Reader") or _("Reader"))
            .. "    " .. data.name, 18, width, true)
        local controls = ButtonTable:new{ width=width, buttons={{
            { text=_("Back"), callback=close_html },
            { text=_("Website"), callback=function()
                self:previewFile(tid, path, render, width, 1, "website", close_html)
            end },
            { text=_("Previous"), callback=function() html:scrollText(-1) end },
            { text=_("Next"), callback=function() html:scrollText(1) end },
        }} }
        local height = Screen:getHeight()-48-measured_h(title,60)-measured_h(controls,100)
        local ok, widget = pcall(function()
            return require("ui/widget/scrollhtmlwidget"):new{
                width=width, height=height, html_body=data.html,
                default_font_size=Screen:scaleBySize(19),
                css=[[
                    body { margin: 0; line-height: 1.3; }
                    h1, h2, h3 { margin: 0.45em 0; }
                    table { border-collapse: collapse; width: 100%; }
                    td, th { border: 1px solid black; padding: 0.3em; }
                    th, pre, blockquote { background-color: #eee; }
                    pre, blockquote { padding: 0.5em; margin: 0.5em 0; }
                    a { color: black; text-decoration: underline; }
                ]],
                html_link_tapped_callback=function(link)
                    local index = tostring(link.uri or link.target or ""):match("^kindlefile:(%d+)$")
                    local entry = index and data.links[tonumber(index)]
                    if entry then self:previewFile(tid, entry.path, render, width) end
                end,
            }
        end)
        if ok and widget.htmlbox_widget.page_count > 0 then
            html = widget
            dialog = InputContainer:new{ covers_fullscreen=true, modal=true,
                onBack=close_html, onClose=close_html,
                FrameContainer:new{ background=Blitbuffer.COLOR_WHITE, padding=12, bordersize=0, margin=0,
                    width=Screen:getWidth(), height=Screen:getHeight(),
                    VerticalGroup:new{ align="left", title, VerticalSpan:new{width=24}, html, controls } } }
            html.dialog = dialog
            html.htmlbox_widget.dialog = dialog
            UIManager:show(dialog, "full")
            return
        end
    end
    local markdown = data.kind == "markdown" or data.kind == "html"
    local text = sanitize_text(data.text or "")
    local chunks = markdown and assistant_chunks(text) or split_chunks(text, 650, 9)
    if #chunks == 0 or text == "" then chunks = { _("Empty file") } end
    local dialog
    local function close()
        if dialog then UIManager:close(dialog); dialog = nil end
        return true
    end
    local function show(n)
        close()
        local body = markdown and render{ kind="assistant", first=true, text=chunks[n], links=data.links }
            or tb(chunks[n], 15, width, "left", Font:getFace("DroidSansMono.ttf", 15))
        local title = single_line(data.name .. "    " .. n .. " / " .. #chunks, 20, width, true)
        local controls = ButtonTable:new{width=width, buttons={{
            {text=_("Back"), callback=close},
            {text=_("Previous"), enabled=n>1, callback=function() if n>1 then show(n-1) end end},
            {text=_("Next"), enabled=n<#chunks, callback=function() if n<#chunks then show(n+1) end end},
        }}}
        local gap = Screen:getHeight()-48-measured_h(title,60)-measured_h(controls,100)-measured_h(body,100)
        dialog = InputContainer:new{ covers_fullscreen=true, modal=true,
            onBack=close, onClose=close,
            FrameContainer:new{ background=Blitbuffer.COLOR_WHITE, padding=12, bordersize=0, margin=0,
                width=Screen:getWidth(), height=Screen:getHeight(),
                VerticalGroup:new{ align="left", title, VerticalSpan:new{width=24}, body,
                    VerticalSpan:new{width=math.max(0,gap)}, controls } } }
        UIManager:show(dialog, "full")
    end
    show(1)
end

function AgentCompanion:showThread(tid, page, subpageMode, fresh, quiet, local_only)
    close_note()
    -- R19 QA (DeepSeek lifecycle 1): a buried thread widget from a
    -- previous Back must be freed when opening a DIFFERENT thread.
    -- Previously only the currently-shown widget was ever closed, so
    -- every A->Back->B cycle leaked a full screen tree in the stack.
    -- The same-thread reuse path keeps it; everything else frees it.
    local buried = self._lastThreadWidgetClosed
    if buried and self._lastThreadWidgetClosedTid ~= nil
        and (self._lastThreadWidgetClosedTid ~= tid or self._threadGeometry ~= layout_key()) then
        UIManager:close(buried, "full")
        self._lastThreadWidgetClosed = nil
        self._lastThreadWidgetClosedTid = nil
    end
    local url = "/api/t/" .. tid
    if page then
        url = url .. "?page=" .. tostring(page)
    end
    if fresh then
        url = url .. (page and "&" or "?") .. "fresh=1"
    end
    -- Paint-first opening: the render body is wrapped so a cached
    -- copy of this page can paint instantly and the network fetch
    -- right after only repaints when content actually changed
    -- (hash-gated inside). No "Loading..." paint: on e-ink that extra
    -- full refresh cost more than the fetch it covered.
    -- quiet (live-tail refresh) skips the cache: no error popups,
    -- the poll loop owns retry messaging.
    local cache_key = tid .. ":" .. tostring(page or "last")
    self._threadDataCache = self._threadDataCache or {}
    -- Back paints the in-memory list before it fetches. A machine session
    -- owns the cached turn pages, while its hub owns the sidebar rows.
    local function sidebar_row()
        local owner = self._ownerAgent or self
        for _, row in ipairs(owner._sidebarData and owner._sidebarData.threads or {}) do
            if row.threadId == tid and row._machineIndex == self._machineIndex then return row end
        end
    end
    local function sync_title(title)
        if type(title) ~= "string" or title == "" then return end
        local row = sidebar_row()
        if row and row.title ~= title then row.title = title end
        local prefix = tid .. ":"
        for key, entry in pairs(self._threadDataCache) do
            if key:sub(1, #prefix) == prefix and entry.data and entry.data.thread then
                entry.data.thread.title = title
            end
        end
    end
    local visit_sent = false
    local function note_visit()
        if visit_sent then return end
        visit_sent = true
        -- Back can repaint from memory before the PC acknowledges the visit.
        local row = sidebar_row()
        if row then row.unread, row.woke, row.attention = false, false, nil end
        local profile = self._storagePrefix
        UIManager:scheduleIn(0.6, function()
            if self._storagePrefix ~= profile then return end
            local resp = http_json("POST", "/api/t/" .. tid .. "/action", "action=visit", 8)
            if not resp or not resp.ok then self._syncVersion = nil end
        end)
    end
    local opening = not page and not quiet and not fresh and not local_only
    local function render_thread(data, brief)
    if not data then
        return false
    end
    -- R22 (DeepSeek thread flicker hardening): keep a just-sent
    -- optimistic user bubble across server refetches while the
    -- turn-item projection lags (the POST returns on CLI exit, but
    -- the user_message row lands later). Tag: _optimisticText on the
    -- cached tail entry. On a fresh fetch whose tail lacks that
    -- text, re-append it (and keep the version stale so the poll
    -- keeps reconciling); once the server copy appears, drop the tag.
    -- Compare raw prompt digests after the last known user ordinal.
    -- Older companions fall back to trimmed text. Keep a 30s TTL so a
    -- genuinely-failed projection can't ghost a bubble forever.
    do
        local _cent = self._threadDataCache[cache_key]
        local _otag = _cent and _cent.data and _cent.data._optimisticText
        -- Cached/optimistic paints already contain the local bubble. Only
        -- a distinct full server payload can acknowledge or expire it.
        if _otag and not brief and not local_only and _cent.data ~= data and data.items
            and (not data.pages or (data.page or 1) >= data.pages) then
            local function _txt(it)
                return tostring(it.text or it.title or ""):match("^%s*(.-)%s*$")
            end
            local _found = false
            local digest = _cent.data._optimisticDigest
            local previous = _cent.data._optimisticAfter
            for _oi = #data.items, 1, -1 do
                local it = data.items[_oi]
                if it.kind == "user" and (not previous or not it.ordinal or it.ordinal > previous)
                    and ((digest and it.promptDigest and digest == it.promptDigest)
                        or ((not digest or not it.promptDigest) and _txt(it) == _otag)) then
                    _found = true
                    break
                end
            end
            if not _found and os.time() - (_cent.data._optimisticAt or _cent.at or 0) < 30 then
                data.items[#data.items + 1] = {
                    kind = "user", text = _otag,
                    startedAt = os.date("!%Y-%m-%dT%H:%M:%S"),
                }
                data._optimisticText = _otag
                data._optimisticDigest = digest
                data._optimisticAfter = previous
                data._optimisticAt = _cent.data._optimisticAt or _cent.at
            end
        end
    end
    if not brief then
        self._threadDataCache[cache_key] = { data = data, at = os.time() }
    end
    local ncache = 0
    for _ck in pairs(self._threadDataCache) do
        ncache = ncache + 1
    end
    if ncache > 12 then
        for _ck2 in pairs(self._threadDataCache) do
            if _ck2 ~= cache_key then
                self._threadDataCache[_ck2] = nil
            end
        end
    end
    local th = data.thread or {}
    -- Live-tail baseline rides along in the detail response now; no
    -- separate /live round-trip before first paint. Assigned even
    -- when empty so a stale baseline from a previous thread cannot
    -- linger. (The sync gen bump happens later, just before render,
    -- so a hash-gated skip keeps the existing poll alive.)
    -- R22: when the optimistic guard re-appended a bubble (server
    -- copy not yet projected), do NOT advance the baseline — keep
    -- it stale so the poll refetches and the tag clears naturally
    -- once the projection lands.
    if type(th.liveVersion) == "string" and not data._optimisticText then
        self._threadLiveVersion = th.liveVersion
    end
    local children = data.children or {}
    local pendings = data.pendingRequests or {}
    -- Pre-build fingerprint gate: when the cheap fingerprint matches
    -- the rendered screen's, skip build_descriptors + hash entirely
    -- (paint-first recheck after a fetch, same-version reopens).
    -- liveVersion is mandatory: without it item-level changes are
    -- invisible to the fingerprint. The exact hash gate below stays
    -- as backstop; fresh=true bypasses both, mirroring it.
    local draft_now = draft_read(self, "thread-" .. tid) or ""
    -- The model picker closes over thread options. Rebuild its callback if a
    -- desktop edit changes a setting that isn't visible in the model strip.
    local options_fp = table.concat({ tostring(th.providerInstanceId or ""), tostring(th.model or ""),
        tostring(th.modelLabel or ""), tostring(th.providerIcon or ""),
        json.encode(th.options or {}), json.encode(th.effortDescriptor or {}) }, "|")
    local page_fp = tostring(data.page or 1) .. "/" .. tostring(data.pages or 1)
    local function compute_fp()
        if type(th.liveVersion) ~= "string" or th.liveVersion == "" then
            return nil
        end
        local ew = self._expandedWorked or {}
        local ew_keys = {}
        for k in pairs(ew) do ew_keys[#ew_keys + 1] = tostring(k) end
        table.sort(ew_keys)
        local ew_parts = {}
        for _, k in ipairs(ew_keys) do
            ew_parts[#ew_parts + 1] = k .. (ew[k] and "=1" or "=0")
        end
        local running_subs_fp = 0
        for _, ch9 in ipairs(children) do
            if ch9.running then running_subs_fp = running_subs_fp + 1 end
        end
        local pend_parts = {}
        for _, pr9 in ipairs(pendings) do
            pend_parts[#pend_parts + 1] = tostring(pr9.requestId or "")
        end
        local items_fp = ""
        local its = data.items or data.messages or {}
        if #its > 0 then
            local function item_probe(it)
                return tostring(it.kind or "?") .. "~" .. tostring(it.status or "")
                    .. "~" .. tostring(it.startedAt or "") .. "~" .. tostring(it.completedAt or "")
                    .. "~" .. tostring(it.runId or "") .. "~" .. #(it.title or it.text or "")
            end
            -- R19 QA (thread S4): probe first + last + a middle item.
            -- A middle-item-only rewrite (streaming tool detail) with
            -- unchanged first/last and length-neutral text was
            -- invisible to this gate and froze indefinitely. The
            -- middle probe closes most of that hole at ~zero cost.
            local mid = its[math.max(1, math.floor(#its / 2))]
            items_fp = #its .. ":" .. item_probe(its[1]) .. ":"
                .. item_probe(mid) .. ":" .. item_probe(its[#its])
        end
        return table.concat({
            tid, tostring(data.page or ""), tostring(data.pages or ""),
            th.liveVersion,
            tostring(th.title or ""), tostring(th.liveActivity or ""),
            tostring(th.waitingOnTask or ""), tostring(th.running or ""), tostring(th.status or ""), tostring(th.waitingForInput or ""),
            tostring(th.settled or ""), tostring(th.snoozed or ""),
            tostring(th.pinned or ""), tostring(th.archived or ""),
            type(th.group) == "table" and json.encode(th.group) or "",
            tostring(th.projectName or ""), tostring(th.ageLabel or ""),
            tostring(th.pendingBackgroundTasks or ""),
            tostring(th.contextTokens or ""), tostring(th.contextMaxTokens or ""),
            tostring(th.model or ""), tostring(th.providerLabel or ""),
            tostring(th.providerInstanceId or ""), options_fp,
            tostring(th.interactionMode or ""), tostring(th.runtimeMode or ""),
            tostring(th.pendingRequestCount or ""), tostring(th.queuedCount or ""),
            tostring(#(th.queuedRuns or {})), tostring(th.parentThreadId or ""),
            tostring(th.childrenTotal or ""), tostring(th.autoSettle or ""),
            tostring(#children), tostring(running_subs_fp),
            table.concat(pend_parts, ","), draft_now,
            table.concat(ew_parts, ","), items_fp,
            th.running and tostring(math.floor(os.time() / 60)) or "",
        }, "|")
    end
    local geometry = layout_key()
    local fp_now = compute_fp()
    if not fresh and self._threadGeometry == geometry and fp_now and fp_now == self._threadFp
        and self._threadFpTid == tid
        and self._lastThreadWidget and self:_inStack(self._lastThreadWidget) then
        return true
    end
    -- Header: title line, then status/model/provider/project/age, then alerts.
    local title_text = tostring(th.title or tid)
    local meta_parts = {}
    local waiting = th.waitingOnTask or th.waitingForInput or num(th.pendingRequestCount) > 0 or #pendings > 0
    if waiting then
        local kind = pendings[1] and pendings[1].kind
        meta_parts[1] = kind == "question" and _("Waiting for input")
            or kind == "approval" and _("Waiting for approval") or _("Waiting")
    elseif th.running or th.status == "running" then
        meta_parts[1] = _("Working")
        if th.liveActivity and th.liveActivity ~= "" then
            meta_parts[1] = meta_parts[1] .. ": " .. trunc_cp(tostring(th.liveActivity), 85)
        end
    elseif th.status == "queued" or num(th.queuedCount) > 0 then
        meta_parts[1] = _("Queued")
    elseif th.status == "interrupted" then
        meta_parts[1] = _("Stopped")
    elseif th.status == "failed" or th.status == "error" then
        meta_parts[1] = _("Failed")
    end
    if th.settled then
        meta_parts[#meta_parts + 1] = "Settled"
    end
    -- Model/provider/context live in the bottom strip near the composer.
    if th.projectName and th.projectName ~= "" then
        meta_parts[#meta_parts + 1] = tostring(th.projectName)
    end
    if th.ageLabel and th.ageLabel ~= "" then
        if th.ageLabel == "now" then
            meta_parts[#meta_parts + 1] = "now"
        else
            meta_parts[#meta_parts + 1] = tostring(th.ageLabel) .. " ago"
        end
    end
    local function fmtk_ctx(n)
        n = tonumber(n) or 0
        if n >= 1000000 then
            local v = string.format("%.1f", n / 1000000):gsub("%.0$", "")
            return v .. "m"
        end
        if n >= 1000 then
            local k = math.floor(n / 1000 + 0.5)
            if k >= 1000 then
                return "1m"
            end
            return k .. "k"
        end
        return tostring(n)
    end
    local meta_lines = { table.concat(meta_parts, " · ") }
    if num(th.pendingBackgroundTasks) > 0 then
        meta_lines[#meta_lines + 1] = _("Background tasks: ") .. tostring(th.pendingBackgroundTasks)
    end
    local ctx_str = nil
    if num(th.contextMaxTokens) > 0 then
        local pct_ctx = math.floor(100 * num(th.contextTokens) / num(th.contextMaxTokens) + 0.5)
        ctx_str = _("Context ") .. pct_ctx .. "% · "
            .. fmtk_ctx(num(th.contextTokens)) .. "/" .. fmtk_ctx(num(th.contextMaxTokens))
    end
    -- Parent navigation is the Parent button in the bottom row; the
    -- raw parent UUID as a header line was a dead end.
    local running_subs = 0
    for _, ch0 in ipairs(children) do
        if ch0.running then
            running_subs = running_subs + 1
        end
    end
    if running_subs > 0 then
        meta_lines[#meta_lines + 1] = "Subagents running: " .. running_subs .. " (tap Subagents below)"
    end
    local meta_text = table.concat(meta_lines, "\n")
    -- Model and effort have their own controls below the composer.
    local strip_parts = {}
    if ctx_str then
        strip_parts[#strip_parts + 1] = ctx_str
    end
    if th.interactionMode == "plan" then
        strip_parts[#strip_parts + 1] = _("Plan")
    end
    if th.runtimeMode == "full-access" then
        strip_parts[#strip_parts + 1] = _("Full access")
    end
    local strip_text = table.concat(strip_parts, " · ")

    -- T3-style blocks: user prompts are right-aligned bubbles, assistant and
    -- tool/detail rows span the full width. Long texts are pre-chunked.
    -- Worked runs start collapsed; tapping one expands its steps inline.
    -- Fold expansion state persists across refreshes (keyed by each
    -- run's stable wid) so a manual expand is not lost on the next
    -- live-tail rebuild.
    local expanded_worked = self._expandedWorked or {}
    self._expandedWorked = expanded_worked
    -- Hill-climb R2 profile hooks (autotest only; no-op otherwise):
    -- times build_descriptors / partition / render separately.
    local _prof_t0 = nil
    if self._atProfile then
        local _sok, _sock = pcall(require, "socket")
        _prof_t0 = (_sok and _sock and _sock.gettime) or os.clock
    end
    local function prof_mark(tag)
        if _prof_t0 then
            local now_p = _prof_t0()
            self:_atLog(string.format("PROF %s ms=%.1f", tag, (now_p - self._prof_last) * 1000))
            self._prof_last = now_p
        end
    end
    if _prof_t0 then
        self._prof_last = _prof_t0()
    end
    local descs = build_descriptors(data, expanded_worked)
    prof_mark("build_descriptors")
    -- R19 QA (thread B2): honor itemsTruncated. The server ships
    -- only the tail 1000 items of an over-long turn; without this
    -- marker the dropped head is indistinguishable from "the turn
    -- started here" and step counts silently understate. A visible
    -- first-row notice makes the truncation explicit. (data is in
    -- scope via the render_data closure parameter.)
    if data.itemsTruncated then
        table.insert(descs, 1, { kind = "assistant",
            text = _("(Earlier items in this turn are not shown - only the most recent 1000.)"),
            first = true })
    end
    if #descs == 0 then
        descs = { { kind = "assistant", text = "(no messages on this page)", first = true } }
    end
    -- Visible-hash gate (like the sidebar): a poll refresh whose
    -- rendered content is identical keeps the current screen and its
    -- poll loop alive instead of flashing a full rebuild. Explicit
    -- Reload / post-send reopens pass fresh=true and always render.
    local thread_hash = table.concat({ title_text, meta_text, strip_text, options_fp, page_fp,
                                       draft_now }, "|")
    for _, dh in ipairs(descs) do
        thread_hash = thread_hash .. "|" .. dh.kind .. ":" .. (dh.text or dh.title or "")
    end
    if not fresh and self._threadGeometry == geometry and self._threadHash == thread_hash and self._threadHashTid == tid
        and self._lastThreadWidget and self:_inStack(self._lastThreadWidget) then
        return true
    end
    self._threadHash = thread_hash
    self._threadHashTid = tid
    self._threadFp = fp_now
    self._threadFpTid = tid

    -- Fullscreen layout metrics. Heights are MEASURED from probe widgets
    -- (TextBoxWidget:getSize forces layout): char-count estimates were too
    -- optimistic at this screen's font scaling and pushed the composer bar
    -- off-screen (seen on device 2026-12-14).
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local frame_pad = 12
    local content_w = screen_w - frame_pad * 2

    -- Landscape and low-resolution screens need bounded chrome. Font
    -- sizes here are logical units; Font:getFace applies scaling itself.
    local compact = compact_layout()
    local function header_title()
        if compact then return single_line(title_text, 22, content_w, true) end
        return label_box(title_text, 22, content_w, true)
    end
    local function header_meta()
        if compact then return single_line(meta_text, 18, content_w, true) end
        return tb(meta_text, 18, content_w, nil, nil, true)
    end

    -- R20 cleanup: delegates to the module tb() with bold=true
    -- (PTF prefix logic now lives in exactly one place). Capture
    -- the module function BEFORE this local shadows the name —
    -- inside the body, `tb` would otherwise resolve to itself.
    local _tb_mod = tb
    local function tb(text, size, width, align)
        return _tb_mod(text, size, width, align, nil, true)
    end
    local prefixes = {
        command = ">_ ",
        tool = "* ",
        file = "",
        error = "! ",
        question = "? ",
    }
    -- TextBoxWidget paints its own background. Match the frame so the
    -- prompt stays filled across line breaks and unused space.
    local bubble_bg = Blitbuffer.COLOR_GRAY_D or Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_WHITE
    local function prompt_text(text, size, width)
        return _tb_mod(text, size, width, nil, nil, true, bubble_bg)
    end
    -- Forward declarations: worked-header taps rebuild descriptors and
    -- re-render (assigned below, once render/partition exist).
    local toggle_worked = nil
    local render = nil
    -- reopenSame/subIdx must be declared HERE: make_block and
    -- toggle_worked (both defined above their current assignment
    -- site) reference them, and Lua would otherwise resolve those
    -- references as globals (nil) at runtime.
    local reopenSame = nil
    local subIdx = nil
    local pending_by_id = {}
    for _, pr0 in ipairs(pendings) do
        if pr0.requestId then
            pending_by_id[tostring(pr0.requestId)] = true
        end
    end
    _mh_check_dims()
    -- R11 readability faces, REVERTED to print/sans per user
    -- preference (2026-12-17): body is the default cfont face at
    -- 18pt. Kept from R11: code monospace (DroidSansMono), spread
    -- heading ladder, weighted estimates. tb_face is the generic
    -- explicit-face textbox builder (bold-marker activation).
    local body_face = Font:getFace("cfont", BODY_SIZE)
    local body_face16 = Font:getFace("cfont", 16)
    local mono_face15 = Font:getFace("DroidSansMono.ttf", 15)
        or Font:getFace("cfont", 15)
    -- R14: faces for the inline-code word flow.
    local flow_faces = {
        normal = body_face,
        bold = Font:getFace("tfont", BODY_SIZE) or body_face,
        mono = mono_face15,
    }
    -- Quote faces (16pt) for the word flow inside blockquotes.
    local q_faces = {
        normal = body_face16,
        bold = Font:getFace("tfont", 16) or body_face16,
        mono = mono_face15,
    }
    -- R20 cleanup: delegates to module tb() with explicit face +
    -- bold activation (was a third copy of the PTF prefix logic).
    -- Must call _tb_mod (the module function), NOT the thread-local
    -- `tb` above — that one takes only 4 params and would drop the
    -- face argument (caught by T4b/T50c/T52).
    local function tb_face(text, face, width, align)
        return _tb_mod(text, nil, width, align, face, true)
    end
    -- Branch-aware height-cache key mirroring make_block below.
    -- Returns key, is_dimen_estimate (branches whose cached value is
    -- an estimate-derived dimen, not a true measure: partition must
    -- keep its 1.18 safety factor on those).
    local function mh_key_compute(d)
        local text = d.text or ""
        if #text > 2048 then
            return nil, false
        end
        if d.kind == "worked" then
            return "w|" .. content_w .. "|" .. (d.title or ""), false
        elseif d.kind == "now" then
            return "n|" .. content_w .. "|" .. text, false
        elseif d.kind == "approval" or d.kind == "question" then
            local pend = d.requestId and pending_by_id[tostring(d.requestId)]
            return (pend and "aqP|" or "aqN|") .. d.kind .. "|" .. content_w .. "|" .. text, pend or false
        elseif d.childThreadId then
            return "ch|" .. d.kind .. "|" .. content_w .. "|" .. text, true
        elseif d.kind == "user" then
            return "u|" .. content_w .. "|" .. text, false
        elseif d.kind == "assistant" then
            if d.links then return nil, false end
            return "a|" .. content_w .. "|" .. text, false
        end
        local step_face = (WORKED_KINDS[d.kind] or d.kind == "todo") and 14 or 15
        return "g|" .. tostring(d.kind) .. "|" .. (d.first and "1" or "0")
            .. "|" .. step_face .. "|" .. content_w .. "|" .. text, false
    end
    -- Memoized wrapper: mh_key is called up to 3x per desc per render
    -- (partition, render loop, make_block) and rebuilds a multi-KB
    -- key string each time. Desc text/kind are immutable within a
    -- render_data call, so caching on the desc table is exact.
    local function mh_key(d)
        if d._mhkey ~= nil then
            return d._mhkey, d._mhest
        end
        local k, e = mh_key_compute(d)
        d._mhkey = k or false
        d._mhest = e
        return k, e
    end
    local function make_block(d)
        if d.kind == "worked" then
            local title_w = tb(d.title, 15, content_w)
            local wkey = mh_key(d)
            local title_h = wkey and _mh_get(wkey) or 42
            if not (wkey and _mh_get(wkey)) then
                pcall(function()
                    local sz = title_w:getSize()
                    if sz and sz.h and sz.h > title_h then
                        title_h = sz.h
                    end
                end)
                if wkey then
                    _mh_put(wkey, title_h)
                end
            end
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = title_h },
                onTap = function()
                    if toggle_worked then
                        toggle_worked(d.wid)
                    end
                end,
                title_w,
            }
        end
        if d.kind == "now" then
            -- Live "now" line under a collapsed Working fold: latest
            -- step, truncated. Same tap target as the header (expand).
            local now_w = tb("> " .. tostring(d.text or ""), 15, content_w)
            local nkey = mh_key(d)
            local nh = nkey and _mh_get(nkey) or 42
            if not (nkey and _mh_get(nkey)) then
                pcall(function()
                    local szn = now_w:getSize()
                    if szn and szn.h and szn.h > nh then
                        nh = szn.h
                    end
                end)
                if nkey then
                    _mh_put(nkey, nh)
                end
            end
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = nh },
                onTap = function()
                    if toggle_worked then
                        toggle_worked(d.wid)
                    end
                end,
                now_w,
            }
        end
        if d.kind == "approval" or d.kind == "question" then
            local body = tb((d.kind == "approval" and "! " or "? ") .. d.text, 15, content_w)
            -- Only rows still pending are tappable; a historical
            -- (answered) approval must not open today's pendings.
            if d.requestId and pending_by_id[tostring(d.requestId)] then
                local aqkey = mh_key(d)
                local aqh = aqkey and _mh_get(aqkey)
                if not aqh then
                    aqh = math.max(42, desc_height(d, content_w))
                    if aqkey then _mh_put(aqkey, aqh) end
                end
                return SidebarRow:new{
                    dimen = Geom:new{ x = 0, y = 0, w = content_w, h = aqh },
                    onTap = function()
                        self:showApprovals(tid, pendings, reopenSame)
                    end,
                    body,
                }
            end
            return body
        end
        if d.childThreadId then
            local chkey = mh_key(d)
            local chh = chkey and _mh_get(chkey)
            if not chh then
                chh = math.max(42, desc_height(d, content_w))
                if chkey then _mh_put(chkey, chh) end
            end
            return SidebarRow:new{
                dimen = Geom:new{ x = 0, y = 0, w = content_w, h = chh },
                onTap = function()
                    self:showThread(tostring(d.childThreadId))
                end,
                tb((d.kind == "error" and "! " or "* ") .. d.text, 14, content_w),
            }
        end
        if d.kind == "user" then
            local bubble_w = bubble_width_for(d.text, content_w)
            -- R13b (device-verified): the server keeps ATX heading
            -- encoding for user text (sized headings like T3), but
            -- bubbles never parsed it, so raw hashes showed. Split
            -- heading lines out and render them at heading size;
            -- the rest stays one textbox (line breaks preserved).
            local inner_w = math.max(120, bubble_w - 24)
            local function user_heading(line)
                local hashes, rest = line:match("^\239\191\178(#+)(.*)$")
                if hashes then
                    local txt = (rest:sub(-3) == PTF_OFF) and rest:sub(1, -4) or rest
                    return math.min(6, #hashes), txt
                end
                local rh, rt = line:match("^%s*(#+)%s+(.-)%s*#*$")
                if rh then
                    return math.min(6, #rh), rt
                end
                return nil, nil
            end
            local has_heading = false
            for _, ln in ipairs(split_lines(d.text)) do
                if user_heading(ln) then has_heading = true break end
            end
            local bubble_child
            if has_heading then
                local parts = {}
                local buf = {}
                local function flush_buf()
                    if #buf > 0 then
                        local joined = table.concat(buf, "\n")
                        -- R14: inline code flows in mono in bubbles too.
                        parts[#parts + 1] = flow_styled(joined, inner_w, flow_faces)
                            or prompt_text(joined, BODY_SIZE, inner_w)
                        buf = {}
                    end
                end
                for _, ln in ipairs(split_lines(d.text)) do
                    local hl, ht = user_heading(ln)
                    if hl and ht and ht ~= "" then
                        -- R13c: VerticalSpan widgets inside the bubble
                        -- frame painted as black bars (device-verified);
                        -- blank-line spacers made gaps unpredictable.
                        -- Headings sit flush (their larger size gives
                        -- enough separation); desc_height prices them.
                        flush_buf()
                        parts[#parts + 1] = prompt_text(PTF_ON .. ht .. PTF_OFF, heading_size(hl), inner_w)
                    else
                        buf[#buf + 1] = ln
                    end
                end
                flush_buf()
                bubble_child = VerticalGroup:new(parts)
            else
                bubble_child = flow_styled(d.text, inner_w, flow_faces)
                    or prompt_text(d.text, BODY_SIZE, inner_w)
            end
            -- R16 (device-verified): without explicit frame width the
            -- frame sized to its child and the group shifted the
            -- bubble right, clipping its right edge off-screen. Pin
            -- width=bubble_w so span+frame exactly fill content_w.
            -- NOTE: HorizontalGroup.align is VERTICAL (top/center/
            -- bottom) — setting "right" made the bubble vanish
            -- off-screen (device-verified); horizontal placement is
            -- the span's job, so leave align alone.
            return HorizontalGroup:new{
                HorizontalSpan:new{ width = content_w - bubble_w - 4 },
                FrameContainer:new{
                    -- R13 (device-verified): the black border painted
                    -- unevenly (heavy top/right, faded bottom/left —
                    -- e-ink ghosting on the frame edge). Borderless
                    -- gray fill reads clean, like T3.
                    background = bubble_bg,
                    bordersize = 0,
                    padding = 10,
                    margin = 0,
                    radius = 22,
                    width = bubble_w,
                    -- R11: user prompts stay in the UI sans (they are
                    -- own short text, sans reads as "mine" vs serif
                    -- answers) but at body size to match.
                    bubble_child,
                },
            }
        elseif d.kind == "assistant" then
            -- T3-style block layout: paragraphs, disc/numbered items
            -- with hanging indents (text column aligned under the item
            -- text, not flush left), bigger bold headings, indented
            -- quotes, rules. Blocks are parsed once per desc.
            local function link_widget(widget, link)
                local under = require("ui/widget/container/underlinecontainer"):new{
                    widget, color = Blitbuffer.COLOR_BLACK, linesize = 2, padding = 0,
                }
                local size = under:getSize()
                return SidebarRow:new{
                    dimen = Geom:new{ x=0, y=0, w=size.w, h=size.h },
                    fileLink = link,
                    onTap = function() self:previewFile(tid, link.path, make_block, content_w) end,
                    under,
                }
            end
            d._blocks = d._blocks or parse_md_blocks(d.text)
            if #d._blocks == 0 then
                return tb_face("", body_face, content_w)
            end
            local widgets = { align = "left" }
            if d.links then
                widgets[1] = HorizontalSpan:new{ width = content_w }
            end
            -- HorizontalGroup bottom-aligns rows, so pad a one-line
            -- marker cell (bullet/number) out to the text height:
            -- the marker then sits beside the FIRST line, like T3.
            local function aligned_cell(marker_wid, text_wid)
                local mh, th2 = 42, 42
                pcall(function()
                    local s = marker_wid:getSize()
                    if s and s.h and s.h > 0 then mh = s.h end
                end)
                pcall(function()
                    local s = text_wid:getSize()
                    if s and s.h and s.h > 0 then th2 = s.h end
                end)
                if th2 > mh then
                    return VerticalGroup:new{
                        marker_wid,
                        VerticalSpan:new{ width = th2 - mh },
                    }
                end
                return marker_wid
            end
            local prev_b = nil
            for _, b in ipairs(d._blocks) do
                local gap = md_block_gap(prev_b, b)
                if gap > 0 then
                    widgets[#widgets + 1] = VerticalSpan:new{ width = gap }
                end
                if b.t == "h" then
                    local hface = Font:getFace("cfont", heading_size(b.level))
                    widgets[#widgets + 1] = flow_styled(b.text, content_w, flow_faces, d.links, link_widget)
                        or tb_face(PTF_ON .. b.text .. PTF_OFF, hface, content_w)
                elseif b.t == "li" then
                    local lvl = b.level or 0
                    local spanw = 4 + lvl * 26
                    -- R14: word-flow when inline code present.
                    local text_wid = flow_styled(b.text, math.max(60, content_w - spanw - 26), flow_faces, d.links, link_widget)
                        or tb_face(b.text, body_face, math.max(60, content_w - spanw - 26))
                    widgets[#widgets + 1] = HorizontalGroup:new{
                        HorizontalSpan:new{ width = spanw },
                        aligned_cell(tb("•", lvl == 0 and BODY_SIZE or 14, 22, "center"), text_wid),
                        HorizontalSpan:new{ width = 4 },
                        text_wid,
                    }
                elseif b.t == "num" then
                    local lvl = b.level or 0
                    local spanw = 4 + lvl * 26
                    -- R13 (device-verified): marker cell was too
                    -- narrow at 18pt ("1.numbered" ran together).
                    -- ~19px/char + padding; gap below widened too
                    -- (6px read as zero at reading distance).
                    local mw = 30 + #tostring(b.marker or "") * 13
                    local text_wid = flow_styled(b.text, math.max(60, content_w - spanw - mw - 12), flow_faces, d.links, link_widget)
                        or tb_face(b.text, body_face, math.max(60, content_w - spanw - mw - 12))
                    widgets[#widgets + 1] = HorizontalGroup:new{
                        HorizontalSpan:new{ width = spanw },
                        aligned_cell(tb(b.marker, BODY_SIZE, mw, "right"), text_wid),
                        HorizontalSpan:new{ width = 12 },
                        text_wid,
                    }
                elseif b.t == "q" then
                    -- R14: quotes flow too (16pt faces for the flow).
                    widgets[#widgets + 1] = HorizontalGroup:new{
                        HorizontalSpan:new{ width = 22 },
                        flow_styled(b.text, math.max(60, content_w - 22), q_faces, d.links, link_widget)
                            or tb_face(b.text, body_face16, math.max(60, content_w - 22)),
                    }
                elseif b.t == "code" then
                    -- R11: monospace face so code blocks read as code.
                    widgets[#widgets + 1] = tb_face(b.text, mono_face15, content_w)
                elseif b.t == "hr" then
                    widgets[#widgets + 1] = VerticalGroup:new{
                        VerticalSpan:new{ width = 2 },
                        LineWidget:new{
                            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 2 },
                            background = Blitbuffer.COLOR_BLACK,
                        },
                        VerticalSpan:new{ width = 2 },
                    }
                else
                    -- R14: paragraphs with inline code word-flow so
                    -- code spans render in mono; plain paragraphs keep
                    -- the single-textbox path.
                    widgets[#widgets + 1] = flow_styled(b.text, content_w, flow_faces, d.links, link_widget)
                        or tb_face(b.text, body_face, content_w)
                end
                prev_b = b
            end
            return VerticalGroup:new(widgets)
        end
        local prefix = d.first and (prefixes[d.kind] or "* ") or "    "
        local step_face = (WORKED_KINDS[d.kind] or d.kind == "todo") and 14 or 15
        return tb(prefix .. d.text, step_face, content_w)
    end
    -- Cached chrome measure: fn builds the (throwaway) probe widget
    -- only on a cache miss. Hill-climb R2: the button-table probe
    -- (5-column dummy labels) costs ~50ms of layout on a cold cache
    -- and title/meta probes ~30ms each; all are pure functions of
    -- content_w (and text length for title/meta, keyed below).
    -- Measure each distinct header. Bold titles can wrap onto another line.
    local function chrome_h(key, fn, fallback)
        local c = _mh_get(key)
        if c then
            return c
        end
        local h = measured_h(fn(), fallback)
        _mh_put(key, h)
        return h
    end
    local has_actions = #children > 0 or th.running or num(th.pendingRequestCount) > 0
        or num(th.queuedCount) > 0 or #(th.queuedRuns or {}) > 0 or #pendings > 0
    local buttons_key = "chrome|btnd|" .. content_w .. "|" .. tostring(has_actions)
    local buttons_meas = _mh_get(buttons_key) or (has_actions and 270 or 180)
    local pagelabel_meas = chrome_h("chrome|pgd|15|" .. content_w, function()
        return tb(_("Page 1 of 1"), 15, content_w)
    end, 40)
    -- Partition descriptors into screenfuls fitting under the header.
    -- Re-runnable: the live-tail "New activity" path re-partitions after
    -- the header grows instead of overflowing the fixed layout.
    local function partition_descs()
        local header_meas = chrome_h("chrome|title|22|" .. content_w .. "|" .. title_text,
                header_title, 90)
            + chrome_h("chrome|meta|18|" .. content_w .. "|" .. meta_text,
                header_meta, 80)
        local bottom = compact and (60 + Screen:scaleBySize(44)) or 150
        local avail_h = screen_h - frame_pad * 2 - header_meas - pagelabel_meas - 34 - buttons_meas - bottom
        avail_h = math.max(64, avail_h)
        local pages = {}
        local cur_page = {}
        local cur_h = 0
        -- Partition height (hill-climb R2): device profile showed
        -- partition = 185ms of a ~325ms thread render. The cost was
        -- desc_height() per descriptor - bubble_width_for() glyph
        -- probing on every uncached user bubble plus repeated
        -- parse_md_blocks (now memoized on d._blocks). Memoize the
        -- estimate per descriptor per open: heights are pure
        -- functions of (kind, text, content_w), and content_w is
        -- fixed within a render_data call. Measured-cache hits stay
        -- exact and still bypass when present.
        local function part_h(dd)
            local k, is_est = mh_key(dd)
            local cached = k and _mh_get(k)
            if cached then
                return is_est and math.ceil(cached * 1.18) or cached
            end
            if dd._ph ~= nil then
                return dd._ph
            end
            local v = math.ceil(desc_height(dd, content_w) * 1.08)
            dd._ph = v
            return v
        end
        -- R16c (device-verified): one oversized user prompt (single
        -- desc taller than avail_h) can never split across subpages,
        -- so the button bar fell off-screen. Split such prompts into
        -- line-chunk user descs priced within the page budget.
        do
            local budget = math.floor(avail_h * 0.92)
            local function chunk_cpl(txt)
                local bw2 = bubble_width_for(txt, content_w)
                return math.max(18, math.floor((bw2 - 24) / 19))
            end
            local split_list = {}
            for _, d in ipairs(descs) do
                if d.kind == "user" and part_h(d) > avail_h then
                    local cpl = chunk_cpl(d.text)
                    local cur_lines, cur_h2 = {}, 0
                    local function flush_chunk()
                        if #cur_lines > 0 then
                            split_list[#split_list + 1] = {
                                kind = "user",
                                text = table.concat(cur_lines, "\n"),
                            }
                            cur_lines, cur_h2 = {}, 0
                        end
                    end
                    for _, ln in ipairs(split_lines(d.text)) do
                        local lh = estimate_wlines(ln, cpl) * 46 + 2
                        if ln:match("^\239\191\178") or ln:match("^%s*#+%s+") then
                            lh = lh * 3
                        end
                        if cur_h2 + lh > budget and #cur_lines > 0 then
                            flush_chunk()
                        end
                        cur_lines[#cur_lines + 1] = ln
                        cur_h2 = cur_h2 + lh
                    end
                    flush_chunk()
                else
                    split_list[#split_list + 1] = d
                end
            end
            descs = split_list
        end
        local carry_h = nil
        prof_mark("partition_chrome")
        for di, d in ipairs(descs) do
            -- Estimate-only partition: measuring every block forces a full
            -- layout per chunk before first paint (huge on long replies).
            -- render() measures the visible page; 1.18x covers wrap waste.
            local h = carry_h or part_h(d)
            carry_h = nil
            local gap = #cur_page > 0 and 8 or 0
            if (d.kind == "user" or d.kind == "worked") and #cur_page > 0
                and cur_h + gap + h <= avail_h then
                -- Keep a prompt (or worked header) with what follows it:
                -- a bubble alone at a page bottom reads as a dead end and
                -- was why own prompts felt invisible.
                local nd = descs[di + 1]
                if nd then
                    local nh = part_h(nd)
                    carry_h = nh
                    if cur_h + gap + h + 8 + nh > avail_h and (h + 8 + nh) <= avail_h then
                        pages[#pages + 1] = cur_page
                        cur_page = {}
                        cur_h = 0
                        gap = 0
                    end
                end
            end
            if cur_h + gap + h > avail_h and #cur_page > 0 then
                pages[#pages + 1] = cur_page
                cur_page = {}
                cur_h = 0
                gap = 0
            end
            cur_page[#cur_page + 1] = d
            cur_h = cur_h + gap + h
        end
        if #cur_page > 0 or #pages == 0 then
            pages[#pages + 1] = cur_page
        end
        prof_mark("partition_loop")
        return pages
    end
    local subpages = partition_descs()
    -- A single long paragraph or unbroken prompt can exceed a whole
    -- landscape page. Split only after real layout proves it necessary.
    -- Each retry strictly reduces the number of blocks or UTF-8 characters.
    local function divide_page(index)
        local current = subpages[index]
        local tail = {}
        if #current > 1 then
            local cut = math.ceil(#current / 2)
            for i = cut + 1, #current do tail[#tail + 1] = current[i] end
            for i = #current, cut + 1, -1 do current[i] = nil end
        else
            local d = current[1]
            if not d or (d.kind ~= "user" and d.kind ~= "assistant") then return false end
            local text = d.text
            local cut = math.floor(#text / 2)
            local space = text:sub(1, cut):match(".*()%s")
            if space and space > cut / 2 then cut = space end
            while cut > 0 and text:byte(cut + 1) >= 128 and text:byte(cut + 1) < 192 do
                cut = cut - 1
            end
            if cut == 0 then return false end
            current[1] = { kind = d.kind, text = text:sub(1, cut), first = d.first }
            tail[1] = { kind = d.kind, text = text:sub(cut + 1), first = false }
        end
        table.insert(subpages, index + 1, tail)
        return true
    end
    prof_mark("partition_tail")
    toggle_worked = function(wid)
        local cur_eff = false
        for _, dd0 in ipairs(descs) do
            if dd0.wid == wid then
                cur_eff = dd0.expanded_effective or false
            end
        end
        expanded_worked[wid] = not cur_eff
        descs = build_descriptors(data, expanded_worked)
        -- Store the toggled render's hash so the next poll compares
        -- against what is on screen (expanded steps change it) and
        -- does not rebuild-and-jump just because the user tapped.
        local toggled_hash = table.concat({ title_text, meta_text, strip_text, options_fp, page_fp,
                                            draft_read(self, "thread-" .. tid) or "" }, "|")
        for _, dh2 in ipairs(descs) do
            toggled_hash = toggled_hash .. "|" .. dh2.kind .. ":" .. (dh2.text or dh2.title or "")
        end
        self._threadHash = toggled_hash
        self._threadHashTid = tid
        self._threadFp = compute_fp()
        self._threadFpTid = tid
        subpages = partition_descs()
        local target = subIdx or 1
        for si, pg in ipairs(subpages) do
            for _, dd in ipairs(pg) do
                if dd.wid == wid then
                    target = si
                end
            end
        end
        render(target)
    end

    local screen_widget
    reopenSame = function()
        -- No pre-close: render() closes the old screen after a
        -- successful fetch, so a failed reopen keeps the user where
        -- they were instead of dumping them on the KOReader home.
        -- Reload and post-mutation callbacks must reach the server even when
        -- both local versions still agree or polling stopped during sleep.
        self:showThread(tid, page, subIdx, true)
    end
    render = function(idx, _retried, follow_tail)
        subIdx = math.min(math.max(1, idx), #subpages)
        if self._lastThreadWidget and self._lastThreadWidget ~= screen_widget then
            UIManager:close(self._lastThreadWidget, "full")
            self._lastThreadWidget = nil
            -- R19 QA (reuse-after-close): closing frees the widget
            -- tree (blitbuffers -> nil). The paint-first reuse path
            -- must never re-show a freed widget, so forget it here.
            -- DeepSeek lifecycle 1: also free a BURIED widget from a
            -- previous thread still sitting in the stack under this
            -- screen (Back leaves it), or every thread switch leaks.
            if self._lastThreadWidgetClosed
                and self._lastThreadWidgetClosed ~= screen_widget then
                UIManager:close(self._lastThreadWidgetClosed, "full")
            end
            self._lastThreadWidgetClosed = nil
            self._lastThreadWidgetClosedTid = nil
        end
        if screen_widget then
            UIManager:close(screen_widget, "full")
            screen_widget = nil
        end
        -- Bottom bar, composer row first (T3-style prompt area), then nav.
        local draft_text_now = draft_read(self, "thread-" .. tid)
        local function after_model_change(optimistic)
            if optimistic then
                local mode = (subIdx >= #subpages) and "last" or subIdx
                if self:showThread(tid, nil, mode, nil, true, true) then return end
            end
            reopenSame()
        end
        local controls = self:modelControls(th, content_w, function(effort)
            if effort then
                self:showEffortPicker(effort, th.options, function(options)
                    self:configureModel(tid, effort, options, after_model_change)
                end)
            else
                self:showModels(tid, after_model_change, th.providerInstanceId, th.model, th.options,
                    th.interactionMode, th.runtimeMode)
            end
        end)
        local row1 = {}
        if self._machines and not th.running then
            row1[#row1 + 1] = {
                text = self._machineName or _("Machine"), kind_tag = "machine",
                callback = function()
                    self:openMachine(true)
                end,
            }
        elseif self._machines and th.running then
            row1[#row1 + 1] = { text = _("Machine (stop first)"), kind_tag = "machine" }
        end
        if #children > 0 then
            row1[#row1 + 1] = {
                text = _("Subagents"),
                kind_tag = "subagents",
                callback = function()
                    self:showSubagents(children, th.childrenTotal)
                end,
            }
        end
        if th.running or num(th.pendingRequestCount) > 0 then
            row1[#row1 + 1] = {
                text = _("Stop"),
                callback = function()
                    local loading = InfoMessage:new{ text = _("Stopping...") }
                    UIManager:show(loading)
                    UIManager:forceRePaint()
                    local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/stop", "", 95)
                    UIManager:close(loading)
                    local msg, is_err = nil, false
                    if resp and resp.ok == false then
                        is_err = true
                        msg = tostring(resp.note or "Stop failed")
                    elseif resp then
                        msg = tostring(resp.note or "Stop requested")
                    else
                        is_err = true
                        msg = _("Stop failed: ") .. tostring(rerr)
                    end
                    if resp and resp.ok then
                        reopenSame()
                    end
                    if is_err then
                        show_error(msg)
                    else
                        show_note(msg)
                    end
                end,
            }
            if th.running then
                row1[#row1 + 1] = {
                    text = _("Force stop"),
                    kind_tag = "force",
                    callback = function()
                        self:confirmForceStop(tid, reopenSame)
                    end,
                }
            end
        end
        if num(th.queuedCount) > 0 and not th.running then
            row1[#row1 + 1] = {
                text = _("Resume queue"),
                kind_tag = "resume",
                callback = function()
                    local loading = InfoMessage:new{ text = _("Working...") }
                    UIManager:show(loading)
                    local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/action", "action=resume_queue", 60)
                    UIManager:close(loading)
                    local msg, is_err = nil, false
                    if resp and resp.ok == false then
                        is_err = true
                        msg = tostring(resp.note or "Resume failed")
                    elseif resp then
                        msg = tostring(resp.note or "Done")
                    else
                        is_err = true
                        msg = _("Resume failed: ") .. tostring(rerr)
                    end
                    reopenSame()
                    if is_err then
                        show_error(msg)
                    else
                        show_note(msg)
                    end
                end,
            }
        end
        local queued_runs = th.queuedRuns or {}
        if #queued_runs > 0 then
            row1[#row1 + 1] = {
                text = _("Queue") .. " (" .. #queued_runs .. ")",
                kind_tag = "queue",
                callback = function()
                    self:showQueue(tid, th, reopenSame)
                end,
            }
        end
        if #pendings > 0 or num(th.pendingRequestCount) > 0 then
            row1[#row1 + 1] = {
                text = _("Approvals") .. " (" .. tostring(#pendings > 0 and #pendings or th.pendingRequestCount) .. ")",
                kind_tag = "approvals",
                callback = function()
                    self:showApprovals(tid, pendings, reopenSame)
                end,
            }
        end
        if #row1 >= 5 then
            for bi3, bb3 in ipairs(row1) do
                if bb3.kind_tag == "subagents" then
                    bb3.text = _("Subs")
                elseif bb3.kind_tag == "approvals" then
                    bb3.text = _("Appr.") .. tostring(bb3.text):sub(10)
                elseif bb3.kind_tag == "resume" then
                    bb3.text = _("Resume")
                elseif bb3.kind_tag == "queue" then
                    bb3.text = _("Queue*")
                elseif bb3.kind_tag == "force" then
                    bb3.text = _("Force")
                end
            end
        end
        local row2 = {
            {
                -- Single back affordance inside a thread: return to
                -- the thread list. Close lives on the list screen.
                text = _("Back"),
                callback = function()
                    -- Paint-first: the last sidebar list (already in memory)
                    -- renders instantly; a background refresh follows in
                    -- 0.4s and repaints only if something actually changed.
                    -- (Was a blocking sync+fetch+decode of ~140KiB before
                    -- the first pixel: 0.4-0.5s on device.)
                    -- Keep the (buried, NOT closed) thread widget
                    -- reference for the paint-first reuse shortcut
                    -- (Back -> rowtap same thread repaints ~0ms
                    -- instead of re-rendering). The widget stays in
                    -- the stack under the sidebar. R19 QA (DeepSeek
                    -- lifecycle 1): remember the buried widget AND
                    -- its tid so opening a DIFFERENT thread closes
                    -- the buried one — otherwise every A->Back->B
                    -- cycle leaked a full screen tree forever.
                    local holder = self._ownerAgent or self
                    holder._lastThreadWidgetClosed = self._lastThreadWidget
                    holder._lastThreadWidgetClosedTid = self._threadFpTid or tid
                    self._lastThreadWidget = nil
                    self:showThreads(nil, nil, true)
                    UIManager:scheduleIn(0.4, function()
                        if holder._sidebarWidget and holder:_inStack(holder._sidebarWidget)
                            and holder:_topWidget() == holder._sidebarWidget then
                            holder:showThreads(true)
                        end
                    end)
                end,
            },
            {
                text = _("Actions"),
                callback = function()
                    self:showThreadActions({
                        threadId = tid,
                        title = th.title,
                        parentThreadId = th.parentThreadId,
                        group = type(th.group) == "table" and th.group or nil,
                        pinned = th.pinned,
                        settled = th.settled,
                        snoozed = th.snoozed,
                        archived = th.archived,
                        autoSettle = th.autoSettle,
                        status = th.status,
                        running = th.running,
                    }, reopenSame)
                end,
            },
        }
        if th.parentThreadId and th.parentThreadId ~= "" then
            row2[#row2 + 1] = {
                text = _("Parent"),
                callback = function()
                    self:showThread(tostring(th.parentThreadId))
                end,
            }
        end
        -- No Older/Newer buttons: paging is book-style (swipe
        -- left/right and edge taps, see swipe_wrap below). No Close
        -- button inside a thread either: Back returns to the list,
        -- and Close lives on the list screen.
        -- Crowded row2 (Back/Actions/Parent): drop Reload only if
        -- the row would exceed 6 cells.
        if #row2 <= 4 then
            row2[#row2 + 1] = {
                text = _("Reload"),
                callback = function()
                    reopenSame()
                end,
            }
        end
        local composer_bar
        if Device:hasDPad() then
            -- ButtonTable participates in KOReader focus navigation.
            row2[#row2 + 1] = { text = _("Message"), callback = function()
                composer_bar.onTap()
            end }
        end
        local buttons = #row1 > 0 and { row1, row2 } or { row2 }

        local buttons_widget = VerticalGroup:new{
            controls,
            LineWidget:new{ dimen = Geom:new{ w = content_w, h = 1 }, background = Blitbuffer.COLOR_DARK_GRAY },
            ButtonTable:new{ width = content_w, buttons = buttons },
        }
        local btn_key_parts = {}
        for _, brow in ipairs(buttons) do
            for _, bcell in ipairs(brow) do
                btn_key_parts[#btn_key_parts + 1] = tostring(bcell.text or "")
            end
            btn_key_parts[#btn_key_parts + 1] = "/"
        end
        local buttons_h = chrome_h("chrome|btns|" .. content_w .. "|" .. table.concat(btn_key_parts, "|"),
            function() return buttons_widget end, buttons_meas)
        _mh_put(buttons_key, buttons_h)
        local children_widgets = {}
        -- Heights already measured this render (blocks/header), so
        -- the spacer correction below reuses them instead of forcing
        -- a second full layout pass over every widget.
        local known_h = {}
        local used_h = 0
        local header_widgets = { header_title(), header_meta() }
        local header_keys = {
            "chrome|title|22|" .. content_w .. "|" .. title_text,
            "chrome|meta|18|" .. content_w .. "|" .. meta_text,
        }
        for hwi, hw in ipairs(header_widgets) do
            children_widgets[#children_widgets + 1] = hw
            local hk = header_keys[hwi]
            local hh = _mh_get(hk)
            if not hh then
                hh = measured_h(hw, 80)
                _mh_put(hk, hh)
            end
            used_h = used_h + hh
        end
        if #subpages > 1 or (data.pages and data.pages > 1) then
            local page_label = _("Page ") .. subIdx .. _(" of ") .. #subpages
            if data.pages and data.pages > 1 then
                page_label = _("Turn ") .. tostring(data.page) .. "/" .. tostring(data.pages)
                    .. " · " .. page_label
            end
            local page_w = tb(page_label, 15, content_w)
            children_widgets[#children_widgets + 1] = page_w
            used_h = used_h + chrome_h("chrome|pg|15|" .. content_w .. "|" .. page_label,
                function() return page_w end, 40)
        end
        -- Separator between the header block and the chat itself.
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 4 }
        used_h = used_h + 4
        children_widgets[#children_widgets + 1] = LineWidget:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 2 },
            background = Blitbuffer.COLOR_BLACK,
        }
        used_h = used_h + 2
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 6 }
        used_h = used_h + 6
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 10 }
        used_h = used_h + 10
        for i, d in ipairs(subpages[subIdx]) do
            -- Height cache FIRST (hill-climb R6): make_block builds
            -- TextBoxWidgets whose getSize() forces full text layout;
            -- on a cached reopen that layout was paid twice (measure
            -- here + paint). When the height is cached, reuse it for
            -- used_h without measuring; make_block still runs for the
            -- visible widgets (paint needs them), but getSize is only
            -- called on a true miss.
            local bk = mh_key(d)
            local bh = bk and _mh_get(bk)
            local bw = make_block(d)
            if i > 1 then
                children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 8 }
                used_h = used_h + 8
            end
            children_widgets[#children_widgets + 1] = bw
            if not bh then
                bh = measured_h(bw, nil)
                if bh then
                    if bk then _mh_put(bk, bh) end
                else
                    bh = desc_height(d, content_w)
                end
            end
            used_h = used_h + bh
            -- Only exact heights go in known_h: cache hits and real
            -- measures. desc_height estimates must be re-measured by
            -- the spacer correction, or the R15 white band returns.
            if bk and _mh_get(bk) == bh then
                known_h[bw] = bh
            end
        end
        -- Bottom strip (model/context) + composer-styled box above the
        -- buttons, T3-style. Tapping the box opens the compose dialog; it
        -- shows the saved draft preview when one exists.
        local strip_w = nil
        -- Separator line above the model strip (like the header rule):
        -- a clear visual break between chat content and the bottom bar.
        local sep_h = 16
        if strip_text and strip_text ~= "" then
            strip_w = compact and single_line(strip_text, 15, content_w, true) or tb(strip_text, 15, content_w)
            used_h = used_h + sep_h + chrome_h("chrome|strip|15|" .. content_w .. "|" .. strip_text,
                function() return strip_w end, 36) + 6
        else
            used_h = used_h + sep_h
        end
        local composer_label = draft_text_now
            and (_("Draft: ") .. trunc_cp(tostring(draft_text_now):gsub("\n", " "), 53))
            or _("Message...")
        local composer_frame = FrameContainer:new{
            background = bubble_bg,
            bordersize = 0,
            padding = 11,
            padding_left = 20,
            padding_right = 20,
            margin = 0,
            radius = 22,
            compact and fixed_line(composer_label, 18, content_w - 40, true)
                or prompt_text(composer_label, 18, content_w - 40),
        }
        local composer_h = chrome_h("chrome|comp|18|" .. (content_w - 40) .. "|" .. composer_label,
            function() return composer_frame end, 64)
        used_h = used_h + composer_h + 6
        composer_bar = SidebarRow:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = composer_h },
            onTap = function()
                self:compose(tid, function(sent_text, resp)
                    -- Optimistic send: the POST already succeeded, so
                    -- append the bubble locally and render from cache
                    -- (no GET, no rebuild fetch). The live poll
                    -- reconciles with the server copy within seconds;
                    -- _threadLiveVersion deliberately stays stale so
                    -- that reconcile is not suppressed.
                    if resp and resp.ok == true and data.items
                        and #data.items > 0
                        and (not data.pages or (data.page or 1) >= data.pages) then
                        local clean = tostring(sent_text or ""):match("^%s*(.-)%s*$")
                        data.items[#data.items + 1] = {
                            kind = "user", text = clean,
                            startedAt = os.date("!%Y-%m-%dT%H:%M:%S"),
                        }
                        -- R22: tag for render_data's projection-lag
                        -- guard (see there). Cleared once the server
                        -- copy appears in a refetch.
                        data._optimisticDigest = resp.promptDigest
                        data._optimisticAfter = nil
                        for i = #data.items - 1, 1, -1 do
                            local it = data.items[i]
                            if it.kind == "user" and it.ordinal then
                                data._optimisticAfter = it.ordinal
                                break
                            end
                        end
                        data._optimisticText = clean
                        data._optimisticAt = os.time()
                        local mode = (subIdx >= #subpages) and "last" or subIdx
                        if self:showThread(tid, nil, mode, nil, true, data) then
                            return
                        end
                    end
                    reopenSame()
                end, function()
                    -- Refresh the composer preview (saved draft) in place.
                    render(subIdx)
                end)
            end,
            composer_frame,
        }
        -- Pin the composer bar to the bottom (T3-style): flexible gap sized
        -- from MEASURED widget heights, so buttons land at the screen bottom.
        local spacer_h = screen_h - frame_pad * 2 - used_h - buttons_h
        if spacer_h < 8 then
            if not _retried and subpages[subIdx] and #subpages[subIdx] > 1 then
                -- Estimates under-counted real heights and the button
                -- row would fall off-screen. Measured heights (and the
                -- real button height) are cached by now: store the
                -- latter under the probe key, repartition exactly,
                -- and render once more.
                _mh_put(buttons_key, buttons_h)
                buttons_meas = buttons_h
                subpages = partition_descs()
                render(follow_tail and #subpages or math.min(subIdx, #subpages), true, follow_tail)
                return
            end
            spacer_h = 8
        end
        local spacer_w = VerticalSpan:new{ width = spacer_h }
        children_widgets[#children_widgets + 1] = spacer_w
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 6 }
        children_widgets[#children_widgets + 1] = LineWidget:new{
            dimen = Geom:new{ x = 0, y = 0, w = content_w, h = 2 },
            background = Blitbuffer.COLOR_BLACK,
        }
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 8 }
        if strip_w then
            children_widgets[#children_widgets + 1] = strip_w
            children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 6 }
        end
        children_widgets[#children_widgets + 1] = composer_bar
        children_widgets[#children_widgets + 1] = VerticalSpan:new{ width = 6 }
        children_widgets[#children_widgets + 1] = buttons_widget
        -- R15b (device-verified): the estimate-based spacer left a
        -- 183px (then 142px) white band under the buttons because
        -- used_h under-counted real widget heights. Re-measure the
        -- assembled list (paint lays these out anyway) and resize
        -- the spacer so the total fills the frame exactly.
        do
            local real_total = 0
            local meas_ok = true
            for _, cw in ipairs(children_widgets) do
                if cw == spacer_w then
                    -- counted via spacer_h below
                else
                    local mh = known_h[cw] or measured_h(cw, nil)
                    if not mh then meas_ok = false break end
                    real_total = real_total + mh
                end
            end
            if meas_ok then
                local need = screen_h - frame_pad * 2 - real_total
                if need < 8 then
                    -- R16b (device-verified): real content taller than
                    -- the frame (long user bubble page) pushed the
                    -- button bar off-screen. The estimate-based retry
                    -- above passed, so repartition once with the
                    -- measured heights now cached, and re-render.
                    if not _retried and subpages[subIdx]
                        and #subpages[subIdx] > 1 then
                        subpages = partition_descs()
                        render(follow_tail and #subpages or math.min(subIdx, #subpages), true, follow_tail)
                        return
                    end
                    if divide_page(subIdx) then
                        render(follow_tail and #subpages or subIdx, true, follow_tail)
                        return
                    end
                    need = 8
                end
                spacer_w.width = need
            end
        end
        local frame_w = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            padding = frame_pad,
            margin = 0,
            radius = 0,
            width = screen_w,
            height = screen_h,
            covers_fullscreen = true,
            VerticalGroup:new(children_widgets),
        }
        -- Book-style paging: swipe left or tap the right edge for the
        -- next page, swipe right or tap the left edge for the previous
        -- page (through subpages, then across turn pages). A swipe
        -- down starting at the very top opens the regular KOReader
        -- main menu, so reader settings stay reachable in-app.
        local function goto_next_page()
            if subIdx < #subpages then
                render(subIdx + 1)
            elseif data.page and data.pages and data.page < data.pages then
                self:showThread(tid, data.page + 1, "first")
            end
        end
        local function goto_prev_page()
            if subIdx > 1 then
                render(subIdx - 1)
            elseif data.page and data.page > 1 then
                self:showThread(tid, data.page - 1, "last")
            end
        end
        local function open_koreader_menu()
            local stack = UIManager._window_stack
            if stack then
                for i = #stack, 1, -1 do
                    local w = stack[i].widget
                    local m = w and w.menu
                    if m and type(m.onShowMenu) == "function" then
                        if pcall(function() m:onShowMenu() end) then
                            return true
                        end
                    end
                end
            end
            local ok_ev, Event = pcall(require, "ui/event")
            if ok_ev and Event then
                pcall(function()
                    UIManager:broadcastEvent(Event:new("ShowMenu"))
                end)
            end
            return false
        end
        local edge_w = math.floor(screen_w * 0.12)
        local tap_bottom = math.max(1, screen_h - buttons_h - (compact and composer_h + 60 or 170))
        -- KOReader's InputContainer:onGesture walks ges_events in pairs()
        -- order and stops at the first handler that returns true, so
        -- registration order is not reliable. The old 44px top strip
        -- was also far too thin for a finger landing point, and the
        -- detector emits 8-way directions ("southwest" etc.) for
        -- diagonal swipes. Keep ONE full-screen swipe zone and decide
        -- inside onSwipe from the contact point (ges.pos = touch-DOWN
        -- point) and direction: down-ish starting in the top 120px
        -- opens the KOReader menu; left/right page. The separate
        -- TopSwipe zone + onTopSwipe handler stay as a harmless
        -- fallback for direct calls (autotest).
        local TOP_ZONE_H = math.min(120, math.floor(screen_h / 6))
        local swipe_wrap = InputContainer:new{
            covers_fullscreen = true,
            dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
            ges_events = {
                Swipe = {
                    GestureRange:new{
                        ges = "swipe",
                        range = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
                    },
                },
                TopSwipe = {
                    GestureRange:new{
                        ges = "swipe",
                        range = Geom:new{ x = 0, y = 0, w = screen_w, h = TOP_ZONE_H },
                    },
                },
                TapPrev = {
                    GestureRange:new{
                        ges = "tap",
                        range = Geom:new{ x = 0, y = 0, w = edge_w, h = tap_bottom },
                    },
                },
                TapNext = {
                    GestureRange:new{
                        ges = "tap",
                        range = Geom:new{ x = screen_w - edge_w, y = 0, w = edge_w, h = tap_bottom },
                    },
                },
            },
            frame_w,
        }
        swipe_wrap.onSwipe = function(self_w, arg, ges)
            local dir = ges and ges.direction or ""
            local pos = ges and ges.pos or nil
            -- Downward-ish (incl. diagonals from the 8-way detector)
            -- starting in the top strip: KOReader main menu.
            if (dir == "down" or dir == "south" or dir == "southeast"
                or dir == "southwest")
                and pos and (pos.y or 999) < TOP_ZONE_H then
                return open_koreader_menu()
            end
            if dir == "left" or dir == "west" then
                goto_next_page()
                return true
            elseif dir == "right" or dir == "east" then
                goto_prev_page()
                return true
            end
            return false
        end
        swipe_wrap.onTopSwipe = function(self_w, arg, ges)
            local dir = ges and ges.direction or ""
            if dir == "down" or dir == "south" or dir == "southeast"
                or dir == "southwest" then
                return open_koreader_menu()
            end
            return false
        end
        swipe_wrap.onTapPrev = function()
            goto_prev_page()
            return true
        end
        swipe_wrap.onTapNext = function()
            goto_next_page()
            return true
        end
        if Device:hasKeys() then
            bind_page_keys(swipe_wrap, goto_prev_page, goto_next_page, row2[1].callback)
        end
        screen_widget = swipe_wrap
        self._lastThreadWidget = screen_widget
        self._threadDisplayKey = cache_key
        self._threadGeometry = geometry
        -- "full" refresh: partial e-ink refreshes leave center-screen ghosts
        -- of the previous screen (seen on device 2026-12-14).
        UIManager:show(screen_widget, "full")
    end

    if subpageMode == "first" then
        subIdx = 1
    elseif type(subpageMode) == "number" then
        subIdx = math.min(math.max(1, subpageMode), #subpages)
    else
        subIdx = #subpages
    end
    self._threadSyncGen = (self._threadSyncGen or 0) + 1
    local follow_tail = subpageMode ~= "first" and type(subpageMode) ~= "number"
    local ok_build, berr = pcall(render, subIdx, false, follow_tail)
    prof_mark("render")
    if not ok_build then
        show_error("Thread screen error: " .. tostring(berr))
    else
        -- Live tail: poll unconditionally (even when opened mid-history);
        -- the poll never yanks a reader off older subpages, it only flags
        -- new activity there. Pauses while a dialog is on top, stops on
        -- Close/reopen via the gen counter + stack check.
        local last_tail_refresh = os.time()
        -- Priority-bypass state: finish/approval events refresh now,
        -- ignoring the tail throttle (steady-state cost zero).
        local prev_running = th.running and true or false
        local prev_pending = num(th.pendingRequestCount)
        local prev_kind = th.liveActivityKind or ""
        local new_activity_shown = false
        local archived_notified = false
        local offline_notified = false
        local function thread_poll(fails, idle)
            -- Capture per scheduled timer, so wake/reuse starts a new chain
            -- without reactivating any callbacks from an older generation.
            local tgen = self._threadSyncGen
            fails = fails or 0
            local delay
            if fails > 0 then
                local delays = { 2, 2, 4, 8, 16, 30, 30, 30 }
                delay = delays[fails + 1] or 30
            else
                -- Idle backoff on quiet threads (battery): 2s -> 15s.
                local idle_delays = { 2, 4, 8, 12, 15 }
                delay = idle_delays[math.min((idle or 0) + 1, #idle_delays)]
            end
            UIManager:scheduleIn(delay, function()
                if tgen ~= self._threadSyncGen or not self._lastThreadWidget
                    or not self:_inStack(self._lastThreadWidget) then
                    return
                end
                local top = self:_topWidget()
                if top and top ~= self._lastThreadWidget then
                    thread_poll(fails, math.min((idle or 0) + 1, 4))
                    return
                end
                local live = http_json("GET", "/api/t/" .. tid .. "/live", nil, 3)
                if tgen ~= self._threadSyncGen or not self._lastThreadWidget then
                    return
                end
                if live and live.error then
                    -- Transient DB failure server-side: retry with
                    -- backoff, never destroy the reading screen.
                    thread_poll(math.min(fails + 1, 7))
                    return
                end
                if live and live.archived and not archived_notified then
                    archived_notified = true
                    show_note(_("This thread was archived"))
                end
                if live and live.exists == false then
                    show_error(_("Thread no longer exists"))
                    local old_widget = self._lastThreadWidget
                    self._lastThreadWidget = nil
                    if old_widget then
                        UIManager:close(old_widget)
                    end
                    self:showThreads()
                    return
                end
                local version = live and live.version or nil
                if not version or version == "" then
                    -- Transient fetch failure: back off and retry instead of
                    -- silently freezing the live tail. One note at the cap
                    -- so a dead tail is visible, not silent.
                    if fails < 7 then
                        thread_poll(fails + 1)
                    elseif not offline_notified then
                        offline_notified = true
                        show_note(_("Live updates lost - tap Reload"))
                        -- Poll stops at the cap; onResume (wake) or
                        -- Reload restarts it via _threadPollRestart.
                    end
                    return
                end
                offline_notified = false
                local changed_now = false
                local cached = self._threadDataCache[cache_key]
                local pending_send = cached and cached.data and cached.data._optimisticText
                local renamed = type(live.title) == "string" and live.title ~= "" and live.title ~= title_text
                if renamed or version ~= self._threadLiveVersion or pending_send then
                    changed_now = true
                    if subIdx >= #subpages and (not data.pages or (data.page or 1) >= data.pages) then
                        -- At the tail: refresh in place, but at most every
                        -- 10s. A full rebuild+render on every 2s poll
                        -- while the agent streams is what made the screen
                        -- lag and flicker; the version stays unconsumed
                        -- until the throttle window passes.
                        -- _threadLiveVersion advances only on a
                        -- successful fetch (inside the new showThread),
                        -- so a failure retries next poll against this
                        -- still-displayed screen.
                        -- 4s while running (live progress should feel
                        -- live), 10s otherwise. Priority events bypass
                        -- the window: thread finished, a new approval
                        -- appeared, or the activity kind changed.
                        local live_running = live.running and true or false
                        local live_pending = num(live.pendingCount)
                        local live_kind = live.activityKind or ""
                        local live_text = tostring(live.activity or "")
                        -- A title can arrive alongside activity of the same kind.
                        -- Never consume that rename in the activity-only fast path.
                        local priority_now = renamed or prev_running ~= live_running
                            or live_pending ~= prev_pending
                            or (live_kind ~= "" and live_kind ~= prev_kind)
                        -- Header-only liveness: if ONLY the activity
                        -- text changed (same kind, still running, no new
                        -- pendings), update the header line in place
                        -- instead of a full detail refetch + rebuild.
                        -- The detail fetch still happens on the next
                        -- version bump (activity text is part of the
                        -- version, consumed below; items reconcile on
                        -- the next non-header change or priority event).
                        local header_only = not pending_send and live_running and not priority_now
                            and not waiting and live_pending == 0
                            and live_text ~= ""
                            and live_text ~= (th.liveActivity or "")
                        prev_running = live_running
                        prev_pending = live_pending
                        prev_kind = live_kind
                        if header_only then
                            th.liveActivity = live_text
                            th.liveActivityKind = live_kind
                            -- Rebuild meta line 1 from the new activity;
                            -- keep settled/project/age suffixes as rendered.
                            -- render() re-reads meta_text, so repartition
                            -- (header height may change by a wrap) then paint.
                            local mlines = {}
                            for ml0 in (meta_text .. "\n"):gmatch("(.-)\n") do
                                mlines[#mlines + 1] = ml0
                            end
                            if #mlines == 0 then
                                mlines = { "" }
                            end
                            -- Preserve suffix parts after the first " · ".
                            local first_line = mlines[1] or ""
                            local dot = first_line:find(" · ", 1, true)
                            local suffix = dot and first_line:sub(dot + 3) or ""
                            mlines[1] = _("Working") .. ": " .. trunc_cp(live_text, 85)
                                .. (suffix ~= "" and (" · " .. suffix) or "")
                            meta_text = table.concat(mlines, "\n")
                            subpages = partition_descs()
                            local ok_h, _herr = pcall(render, subIdx)
                            -- R19 QA: consume the version ONLY when the
                            -- render actually succeeded. A swallowed
                            -- failure used to mark the change seen and
                            -- never retry — the header froze silently.
                            if ok_h then
                                self._threadLiveVersion = version
                            end
                            thread_poll(0, 0)
                            return
                        end
                        if not priority_now
                            and os.time() - last_tail_refresh < (live_running and 2 or 10) then
                            thread_poll(0, 0)
                            return
                        end
                        last_tail_refresh = os.time()
                        local ok_refresh = self:showThread(tid, page, "last", nil, true)
                        if ok_refresh then
                            -- A finish displayed at the live tail has been seen.
                            if th.running and not live_running and live.runStatus == "completed" then
                                visit_sent = false
                                note_visit()
                            end
                            -- A rebuilt screen starts its own chain. Only a
                            -- hash-gated refresh needs the current one.
                            if tgen == self._threadSyncGen then thread_poll(0, 0) end
                            return
                        end
                        if not offline_notified then
                            offline_notified = true
                            show_note(_("Live update failed - retrying"))
                        end
                        thread_poll(math.min(fails + 1, 7))
                        return
                    end
                    self._threadLiveVersion = version
                    -- Keep the reader on the current page even when the name changes.
                    if renamed then
                        title_text = live.title
                        th.title = title_text
                        sync_title(title_text)
                    end
                    if not new_activity_shown or renamed then
                        if not new_activity_shown then
                            new_activity_shown = true
                            meta_text = meta_text .. "\n" .. _("New activity - tap Reload")
                        end
                        subpages = partition_descs()
                        local ok_na = pcall(render, subIdx)
                        if not ok_na then
                            -- R19 QA: never swallow a poll-path render
                            -- failure silently. The version was already
                            -- consumed above; surface so the user knows
                            -- to Reload instead of staring at stale text.
                            show_error(_("T3 Kindle: screen update failed\n") ..
                                _("Tap Reload to refresh."))
                        end
                    end
                end
                thread_poll(0, changed_now and 0 or (idle or 0) + 1)
            end)
        end
        self._threadPollRestart = function()
            offline_notified = false
            thread_poll(0, 0)
        end
        thread_poll()
    end
    return ok_build
    end
    local function render_data(data, brief, cached)
        if not local_only and not cached and data and data.thread then
            sync_title(data.thread.title)
        end
        local shown = render_thread(data, brief)
        if shown and opening and not brief then note_visit() end
        return shown
    end
    -- Local-only render (optimistic send): paint the tail entry we
    -- already hold, mutated with the sent message; the live poll
    -- reconciles against the server within seconds. Cache keys vary
    -- with the requested page, so scan for this thread's tail entry.
    if local_only then
        if type(local_only) == "table" then return render_data(local_only) end
        -- R19 QA (DeepSeek thread 5): prefer the NEWEST tail entry,
        -- not pairs() order. With both "tid:last" and "tid:N" cached,
        -- pairs() could pick the stale one and lose the optimistic
        -- bubble. Track the newest tail by cache timestamp.
        local prefix = tid .. ":"
        local best_data, best_at = nil, -1
        for ckey, cent in pairs(self._threadDataCache) do
            if ckey:sub(1, #prefix) == prefix and cent.data
                and (not cent.data.pages or (cent.data.page or 1) >= cent.data.pages) then
                local at = tonumber(cent.at) or 0
                if at > best_at then
                    best_at = at
                    best_data = cent.data
                end
            end
        end
        if best_data then
            return render_data(best_data)
        end
        -- No tail entry cached: fall through to the normal fetch path.
    end
    -- Paint-first path (explicit opens only): render the cached copy
    -- now, force the paint, then fetch BEHIND the paint; the hash gate
    -- inside render_data repaints only if the fresh copy differs.
    -- Speed pass (2026-12-17): the fetch used to block inside this
    -- call, so a cached reopen measured ~560ms (render + paint + full
    -- GET) vs ~190ms cold. Now:
    --  - cache <120s: paint and return, NO background fetch at all
    --    (the live poll reconciles within seconds anyway). Measured
    --    cached reopen still ~440ms: that is render_data itself
    --    (build_descriptors + partition + make_block for the page,
    --    ~2 renders when the fingerprint gate sees the widget change).
    --    Hill-climb round 2: reuse the already-painted widget when
    --    reopening the same cached page (Back -> rowtap) instead of
    --    re-rendering: paint is a no-op flash, cost ~0.
    --  - stale cache (120-600s): paint, then a scheduled refresh paints
    --    only if this exact thread screen is still on top (same
    --    pattern as Usage/Back).
    local function paint_first_cached()
        local hit = self._threadDataCache[cache_key]
        if not hit then
            return nil
        end
        local age_c = os.time() - (hit.at or 0)
        if age_c >= 600 then
            return nil
        end
        -- Test stubs drive scheduleIn synchronously and swap fixtures
        -- for the same tid within the same second; a fresh-cache
        -- shortcut would show the previous fixture. Detect the stub
        -- scheduleIn by its immediate execution (pf_probe_done).
        if pf_probe_done(self) then
            return nil
        end
        -- Reuse path: the exact cached page was just painted for this
        -- tid (Back -> rowtap the same thread, or a same-page reopen).
        -- Back clears _lastThreadWidget so a failed reopen cannot
        -- strand the user; the Closed reference preserves identity for
        -- this check. Re-rendering costs ~440ms for zero pixels
        -- changed; just re-show the same widget and return.
        local row = sidebar_row()
        local renamed = row and row.title and row.title ~= "" and hit.data and hit.data.thread
            and hit.data.thread.title ~= row.title
        if renamed then sync_title(row.title) end
        local reuse_w = self._lastThreadWidgetClosed
        -- R19 QA: reuse only a widget still in the window stack. A
        -- widget closed by render() above is freed (its blitbuffers
        -- are nil) even when _lastThreadWidgetClosed was not cleared
        -- on every path; re-showing it is the known device crash.
        if reuse_w and not self:_inStack(reuse_w) then
            reuse_w = nil
            self._lastThreadWidgetClosed = nil
            self._lastThreadWidgetClosedTid = nil
        end
        if not renamed and reuse_w and self._threadGeometry == layout_key() and self._threadFpTid == tid and self._threadDisplayKey == cache_key
            and hit.data and hit.data.thread
            and hit.data.thread.liveVersion == self._threadLiveVersion
            and age_c < 120 then
            if self:_topWidget() ~= reuse_w then
                UIManager:show(reuse_w, "full")
            else
                UIManager:forceRePaint()
            end
            self._lastThreadWidget = reuse_w
            self._lastThreadWidgetClosed = nil
            self._lastThreadWidgetClosedTid = nil
            self._threadSyncGen = (self._threadSyncGen or 0) + 1
            if self._threadPollRestart then self._threadPollRestart() end
            if opening then note_visit() end
            return true
        end
        local cached_widget = nil
        local ok_cached = render_data(hit.data, false, true)
        if not (ok_cached and self._lastThreadWidget) then
            return ok_cached
        end
        cached_widget = self._lastThreadWidget
        UIManager:forceRePaint()
        if age_c < 120 then
            -- Fresh enough: skip the background fetch entirely.
            return true
        end
        local gen_cached = self._threadSyncGen
        UIManager:scheduleIn(0.35, function()
            if gen_cached ~= self._threadSyncGen then
                return
            end
            if not cached_widget or not self:_inStack(cached_widget)
                or self:_topWidget() ~= cached_widget then
                return
            end
            local data2 = http_json("GET", url, nil, 95)
            if not data2 then
                return
            end
            if gen_cached ~= self._threadSyncGen then
                return
            end
            if not cached_widget or not self:_inStack(cached_widget)
                or self:_topWidget() ~= cached_widget then
                return
            end
            render_data(data2)
        end)
        return true
    end
    -- A live version describes the whole thread, not a turn page. Only
    -- reuse cached data for an actual navigation, never a same-page reload.
    if not quiet and not fresh and not (self._threadDisplayKey == cache_key
        and self._lastThreadWidget and self:_inStack(self._lastThreadWidget)) then
        local pf = paint_first_cached()
        if pf ~= nil then return pf end
    end
    if not fresh then
        -- 3s reachability probe first: avoids burning the 95s timeout
        -- per base on a dead/stale address before showing a plain error.
        local _ver0, reachable0, probe_err0 = self:_syncFetch(8)
        if not reachable0 then
            if not quiet then
                show_error(_("T3 Kindle: connection failed\n")
                    .. tostring(probe_err0 or "PC companion unreachable on all addresses."))
            end
            return false
        end
    end
    -- Hill-climb R5/R7 cold-open: brief fetch first (header only,
    -- ~18KB), paint it, then the full segment behind. Cold opens
    -- previously blocked on the whole 257KB detail (~280ms server +
    -- decode). Brief paints in ~50ms; items land <0.5s later via a
    -- scheduled full fetch that repaints only if still on top.
    -- R7 (device-measured): cold rowtap/thread_open still ~500ms
    -- because render_data(brief) itself runs the full pipeline
    -- (build_descriptors over the EMPTY item list is cheap, but
    -- partition chrome probes + first render measure ~150ms, and
    -- the scheduled full fetch then re-renders ~300ms; the probe
    -- measures until return, which included the brief render).
    -- Fix: return immediately after the brief PAINT (widget shown),
    -- before scheduling: the tap feels instant; items paint behind.
    -- Quiet (live-tail) and fresh (Reload/mutation) keep the direct
    -- full fetch: they already own the screen.
    if not quiet and not fresh and not local_only then
        local brief_url = url .. (page and "&" or "?") .. "brief=1"
        local bdata, berr = http_json("GET", brief_url, nil, 30)
        if bdata and bdata.thread then
            local bw = nil
            local ok_b = render_data(bdata, true)
            if ok_b and self._lastThreadWidget then
                bw = self._lastThreadWidget
                UIManager:forceRePaint()
                local gen_b = self._threadSyncGen
                -- Schedule AFTER paint; return now so the measured
                -- tap cost is brief-fetch + brief-paint only.
                UIManager:scheduleIn(0.05, function()
                    if gen_b ~= self._threadSyncGen then
                        return
                    end
                    if not bw or not self:_inStack(bw)
                        or self:_topWidget() ~= bw then
                        return
                    end
                    local fdata = http_json("GET", url, nil, 95)
                    if not fdata then
                        -- The placeholder never replaces a full cached page.
                        show_error(_("T3 Kindle: thread failed to load\n") ..
                            _("Tap Reload to retry."))
                        return
                    end
                    if gen_b ~= self._threadSyncGen then
                        return
                    end
                    if not bw or not self:_inStack(bw)
                        or self:_topWidget() ~= bw then
                        return
                    end
                    render_data(fdata)
                end)
                return true
            end
            if ok_b then
                return true
            end
        end
        -- Brief failed: fall through to the full fetch + honest error.
    end
    local data, err = http_json("GET", url, nil, 95)
    if not data then
        if not quiet then
            show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
        end
        return false
    end
    return render_data(data)
end

function AgentCompanion:composeGeneric(title, sendFn, afterFn, draftKey, onCancelFn)
    local dialog
    local saved_draft = draft_read(self, draftKey)
    local function do_send()
        local text = dialog_text_of(dialog)
        if not text or text == "" then
            UIManager:close(dialog, "full")
            -- Empty Send behaves like an empty Cancel: clear any
            -- saved draft and refresh the composer preview.
            local msg, is_err = nil, false
            if draftKey and saved_draft then
                draft_clear(self, draftKey)
                msg = _("Draft cleared")
            else
                msg = _("Nothing sent: empty message")
                is_err = true
            end
            if onCancelFn then
                onCancelFn()
            end
            if is_err then
                show_error(msg)
            else
                show_note(msg)
            end
            return
        end
        local loading = InfoMessage:new{ text = _("Sending...") }
        UIManager:show(loading)
        -- No forceRePaint: the send blocks synchronously either way,
        -- so the flush only cost a full e-ink paint (~0.3-1s) for a
        -- spinner nobody could interact with. The landing paint is
        -- the feedback.
        local resp, rerr = sendFn(text)
        UIManager:close(loading)
        local msg, is_err = nil, false
        if resp and resp.ok == false then
            is_err = true
            msg = tostring(resp.note or "Message rejected")
        elseif resp then
            draft_clear(self, draftKey)
            msg = tostring(resp.note or "Sent")
        else
            is_err = true
            msg = _("Send failed: ") .. tostring(rerr)
        end
        if is_err and draftKey and not draft_write(self, draftKey, text) then
            show_error(msg .. " " .. _("Draft save failed. Your text is still open."))
            return
        end
        UIManager:close(dialog, "full")
        -- Land first, feedback second: a note shown before the
        -- reopened screen ends up buried underneath it. A definite
        -- rejection (resp.ok == false) sent nothing, so the full
        -- reopen refetch is wasted: a local re-render refreshes the
        -- saved-draft preview instead. Only the ambiguous case
        -- (resp == nil: outcome unknown) needs the refetch to check
        -- whether the message actually landed.
        if resp and resp.ok == false then
            if onCancelFn then
                onCancelFn()
            end
        elseif afterFn then
            afterFn(text, resp)
        end
        if is_err then
            show_error(msg)
        else
            show_note(msg)
        end
    end
    local function do_cancel()
        local text = dialog_text_of(dialog)
        local msg
        if text and text ~= "" and draftKey then
            if draft_write(self, draftKey, text) then
                msg = _("Draft saved")
            else
                show_error(_("Draft save failed. Your text is still open."))
                return
            end
        elseif (not text or text == "") and draftKey and saved_draft then
            draft_clear(self, draftKey)
            msg = _("Draft cleared")
        end
        UIManager:close(dialog, "full")
        if onCancelFn then
            onCancelFn()
        end
        if msg then show_note(msg) end
    end
    local function insertSkill()
        local configured = self._skills
        local names = type(configured) == "table" and configured or {
            { name = "review", prefix = "/" },
            { name = "unslop", prefix = "/" },
            { name = "security-best-practices", prefix = "/" },
            { name = "commit", prefix = "/" },
            { name = "query", prefix = "/" },
        }
        -- T3 Code's desktop cache is the source of truth. Keep the configured
        -- list as an offline fallback and never send paths or credentials to Kindle.
        if not self._command_catalog then
            local catalog = http_json("GET", "/api/commands", nil, 8)
            if type(catalog) == "table" and type(catalog.items) == "table" then
                self._command_catalog = catalog.items
            end
        end
        if type(self._command_catalog) == "table" and #self._command_catalog > 0 then
            names = self._command_catalog
        end
        local function show_menu(filter)
            filter = (filter or ""):lower()
            local items, menu = {}, nil
            items[#items + 1] = { text = _("Search skills and commands"), callback = function()
                UIManager:close(menu)
                local search
                search = MultiInputDialog:new{ title = _("Search skills and commands"), fields = {{ text = filter, hint = _("Search") }}, buttons = {{
                    { text = _("Cancel"), callback = function() UIManager:close(search) end },
                    { text = _("Search"), callback = function()
                        local q = search.input_fields and search.input_fields[1] and search.input_fields[1]:getText() or ""
                        UIManager:close(search); show_menu(q)
                    end },
                }} }
                UIManager:show(search, "full")
            end }
            for _, skill in ipairs(names) do
                if type(skill) == "table" and type(skill.name) == "string" then
                    local label = ((skill.prefix == "$" and "$" or "/") .. skill.name)
                    local hay = (label .. " " .. (skill.description or "")):lower()
                    if filter == "" or hay:find(filter, 1, true) then
                        local value = label .. " "
                        items[#items + 1] = { text = value, callback = function()
                            UIManager:close(menu)
                            if dialog.input_fields and dialog.input_fields[1] then dialog.input_fields[1]:setText(value) end
                        end }
                    end
                end
            end
            items[#items + 1] = { text = _("Cancel"), callback = function() UIManager:close(menu) end }
            menu = Menu:new{ title = _("Skills and commands"), item_table = items, width = Screen:getWidth(), height = Screen:getHeight() }
            UIManager:show(menu, "full")
        end
        show_menu("")
    end
    dialog = MultiInputDialog:new{
        title = saved_draft and (title .. " [draft]") or title,
        fields = {
            {
                text = saved_draft or "",
                hint = _("Type your message"),
                label = _("Message"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = do_cancel,
                },
                {
                    text = _("Send"),
                    callback = do_send,
                },
            },
            {
                {
                    text = _("/ Skills and commands"),
                    callback = insertSkill,
                },
            },
        },
        enter_callback = do_send,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function AgentCompanion:compose(tid, after, on_cancel)
    self:composeGeneric(_("Message to agent"), function(text)
        return http_json("POST", "/api/t/" .. tid .. "/send", "text=" .. form_encode(text), 95)
    end, function(text, resp)
        if after then
            after(text, resp)
        end
    end, "thread-" .. tid, on_cancel)
end

-- Model options are supplied by T3. Older companions only expose one effort
-- list. An explicitly empty descriptor list means the model has no controls.
local function model_descriptors(model)
    if type(model.optionDescriptors) == "table" then return model.optionDescriptors end
    if model.effortOption and model.effortOption ~= ""
        and type(model.efforts) == "table" and #model.efforts > 0 then
        local choices = {}
        for idx, value in ipairs(model.efforts) do
            choices[#choices + 1] = { id = value, label = value }
        end
        return { { id = model.effortOption, type = "select", label = _("Effort"), options = choices } }
    end
    return {}
end

local function model_options_form(model, options)
    -- KOReader JSON encoders differ on whether an empty table is [] or {}.
    if not model.optionDescriptors and model.effortOption then
        for idx, opt in ipairs(options) do
            if opt.id == model.effortOption then
                return "&optionId=" .. form_encode(opt.id) .. "&optionValue=" .. form_encode(opt.value)
            end
        end
    end
    return "&options=" .. form_encode(#options == 0 and "[]" or json.encode(options))
end

local function effort_descriptor(model)
    for _, desc in ipairs(model_descriptors(model)) do
        if desc.type == "select" and type(desc.options) == "table" and #desc.options > 0
            and (desc.id == model.effortOption or desc.id == "reasoningEffort"
                or desc.id == "effort" or desc.id == "variant") then
            return desc
        end
    end
end

local function effort_value(desc, options)
    for _, option in ipairs(options or {}) do
        if option.id == desc.id then return option.value end
    end
end

function AgentCompanion:modelControls(th, width, select_control)
    local CenterContainer = require("ui/widget/container/centercontainer")
    local cached = self._modelsCache and self._modelsCache.data
    local match
    for _, m in ipairs(cached and cached.models or {}) do
        if m.provider == th.providerInstanceId and m.model == th.model then match = m break end
    end
    local label = th.modelLabel
    if not label or label == "" then
        label = th.model and th.model ~= "" and _pretty_model_name(th.model) or _("Model")
    end
    local model = { provider = th.providerInstanceId, model = th.model, label = label,
        icon = th.providerIcon or (match and (match.icon or match.driver)) or th.providerInstanceId,
        optionDescriptors = th.effortDescriptor and { th.effortDescriptor } or nil }
    local desc = effort_descriptor(model) or (match and effort_descriptor(match))
    if desc then model.optionDescriptors = { desc } end
    -- Keep room for the 44px icon and the scaled label.
    local h = math.max(48, Screen:scaleBySize(28), math.min(86, Screen:scaleBySize(42)))
    local function control(kind, w, text, with_icon, callback)
        local icon_size = 44
        local name = TextWidget:new{ text = text, face = Font:getFace("cfont", 19), bold = true,
            max_width = w - (with_icon and icon_size + 40 or 24) }
        local content = name
        if with_icon then
            content = HorizontalGroup:new{ align = "center", providerImage(self, model.icon, icon_size),
                HorizontalSpan:new{ width = 16 }, name }
        end
        return SidebarRow:new{
            buttonLabel = kind, onTap = callback,
            dimen = Geom:new{ x = 0, y = 0, w = w, h = h },
            CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, content },
        }
    end
    local effort_w = desc and math.floor(width * 0.34) or 0
    local row = { align = "center",
        control("Model", width - effort_w, label, true, function() select_control() end) }
    if desc then
        local value = effort_value(desc, th.options) or desc.currentValue or desc.defaultValue
        local name = value or _("Default")
        for _, opt in ipairs(desc.options) do
            if opt.id == value or (value == nil and opt.isDefault) then
                name = opt.label or opt.id
                break
            end
        end
        row[2] = LineWidget:new{ dimen = Geom:new{ w = 1, h = math.min(h, 54) }, background = Blitbuffer.COLOR_DARK_GRAY }
        row[3] = control("Effort", effort_w - 1, tostring(name), false, function() select_control(model) end)
    end
    return HorizontalGroup:new(row)
end

function AgentCompanion:showEffortPicker(model, current, apply)
    local desc = effort_descriptor(model)
    if not desc then return end
    local selected = effort_value(desc, current)
    local menu, items = nil, {}
    local function choice(value, label)
        local active = selected == value or (selected == nil and value == "t3:default")
        items[#items + 1] = { text = (active and "[now] " or "") .. label, callback = function()
            UIManager:close(menu)
            if active then return end
            -- T3 replaces the entire selection. Keep Fast and other settings,
            -- including explicitly disabled booleans.
            local options = {}
            for _, opt in ipairs(current or {}) do
                if opt.id ~= desc.id then options[#options + 1] = opt end
            end
            if value ~= nil then options[#options + 1] = { id = desc.id, value = value } end
            apply(options)
        end }
    end
    local has_default = false
    for _, opt in ipairs(desc.options) do
        if opt.id == "t3:default" then has_default = true end
    end
    if not has_default then choice(nil, _("Default")) end
    for _, opt in ipairs(desc.options) do choice(opt.id, opt.label or tostring(opt.id)) end
    items[#items + 1] = { text = _("Cancel"), callback = function() UIManager:close(menu) end }
    menu = Menu:new{ title = desc.label or _("Effort"), item_table = items,
        width = Screen:getWidth(), height = Screen:getHeight() }
    UIManager:show(menu, "full")
end

function AgentCompanion:configureModel(tid, model, options, after, models)
    local loading = InfoMessage:new{ text = _("Setting model...") }
    UIManager:show(loading)
    UIManager:forceRePaint()
    local body = "provider=" .. form_encode(model.provider) .. "&model=" .. form_encode(model.model)
        .. model_options_form(model, options)
    local resp, err = http_json("POST", "/api/t/" .. tid .. "/configure", body, 95)
    UIManager:close(loading)
    if not resp or resp.ok == false then
        show_error(_("Model switch failed: ") .. tostring(resp and resp.note or err))
        return
    end
    local patched = false
    local prefix = tid .. ":"
    for key, entry in pairs(self._threadDataCache or {}) do
        local thread = entry.data and entry.data.thread
        if thread and key:sub(1, #prefix) == prefix then
            if thread.providerInstanceId ~= model.provider then
                thread.providerLabel = model.providerLabel or model.provider
            end
            thread.model = model.model
            thread.modelLabel = model_display_label(model, models)
            thread.providerIcon = model.icon or model.driver or model.provider
            thread.effortDescriptor = effort_descriptor(model)
            thread.providerInstanceId = model.provider
            thread.options = type(resp.options) == "table" and resp.options or options
            patched = true
        end
    end
    if after then after(patched) end
    show_note(tostring(resp.note or _("Model set")))
end

local function refresh_model_catalog(self, menu, reopen)
    local loading = InfoMessage:new{ text = _("Refreshing models...") }
    UIManager:show(loading)
    UIManager:forceRePaint()
    local data, err = http_json("GET", "/api/models?fresh=1", nil, 95)
    UIManager:close(loading)
    if not data or type(data.models) ~= "table" then
        show_error(_("Model refresh failed: ") .. tostring(err or _("Invalid catalog")))
        return
    end
    self._modelsCache = { data = data, at = os.time() }
    models_disk_save(self, data)
    UIManager:close(menu)
    reopen()
end

function AgentCompanion:showModelOptions(model, current_options, on_apply, on_cancel, is_new)
    local descriptors = model_descriptors(model)
    -- Stage a private copy. Apply only options this model advertises.
    local values = {}
    for idx, option in ipairs(current_options or {}) do
        if option.id and option.value ~= nil then values[option.id] = option.value end
    end
    local function apply()
        local options = {}
        for idx, desc in ipairs(descriptors) do
            local id = desc.id
            if values[id] ~= nil then
                options[#options + 1] = { id = id, value = values[id] }
            end
        end
        on_apply(options)
    end
    local function open_menu(title, items)
        local menu
        for idx, item in ipairs(items) do
            local action = item.callback
            item.callback = function()
                UIManager:close(menu)
                action()
            end
        end
        menu = Menu:new{ title = title, item_table = items,
            width = Screen:getWidth(), height = Screen:getHeight() }
        UIManager:show(menu, "full")
    end
    local render
    local function choose(desc, choices, default_label)
        local selected = values[desc.id]
        local items = {}
        local function add_choice(value, label)
            items[#items + 1] = {
                text = (selected == value and "[now] " or "") .. label,
                callback = function()
                    values[desc.id] = value
                    render()
                end,
            }
        end
        add_choice(nil, default_label)
        for idx, opt in ipairs(choices) do
            local label = opt.label or tostring(opt.id)
            if type(opt.description) == "string" and opt.description ~= "" then
                label = label .. " (" .. opt.description .. ")"
            end
            add_choice(opt.id, label)
        end
        items[#items + 1] = { text = _("Back"), callback = render }
        open_menu(desc.label or desc.id, items)
    end
    render = function()
        local items = {}
        for idx, desc in ipairs(descriptors) do
            local choices = desc.options
            if desc.type == "boolean" then
                choices = { { id = true, label = _("On") }, { id = false, label = _("Off") } }
            end
            if desc.id and (desc.type == "boolean" or desc.type == "select")
                and type(choices) == "table" and #choices > 0 then
                local selected, default = values[desc.id], desc.currentValue
                if default == nil then default = desc.defaultValue end
                local label, default_label = tostring(selected), _("Default")
                for idx, opt in ipairs(choices) do
                    local name = opt.label or tostring(opt.id)
                    if opt.id == selected then label = name end
                    if opt.id == default or (default == nil and opt.isDefault) then
                        default_label = _("Default") .. " (" .. name .. ")"
                    end
                end
                items[#items + 1] = {
                    text = (desc.label or desc.id) .. ": " .. (selected == nil and default_label or label),
                    callback = function() choose(desc, choices, default_label) end,
                }
            end
        end
        items[#items + 1] = { text = is_new and _("Start and send") or _("Apply"), callback = apply }
        items[#items + 1] = { text = _("Cancel"), callback = on_cancel }
        open_menu(model.label or model_display_label(model, nil), items)
    end
    render()
end

-- KOReader Menu reserves state_w to the left of the label on every page.
-- Use a fresh widget per row so paging can free each image independently.
local function model_menu(self, title, items)
    local size = math.max(22, math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.03))
    local Size = require("ui/size")
    local content_w = Screen:getWidth() - 2 * (Size.border.window + Size.padding.fullscreen)
    local star_path = self.path .. "/icons/ui-star.png"
    for _, row in ipairs(items) do
        local m = row.providerModel
        if m and m.provider then
            local icon = providerImage(self, m.icon or m.driver or m.provider, size)
            row.state = icon
            if m.favorite then
                -- The state layer sits behind the label. Reserve the right edge
                -- in Menu's text layout too, so long names stop before the star.
                if icon_exists(star_path) then
                    row.mandatory = string.rep(" ", 6)
                    row.state = HorizontalGroup:new{
                        align = "center", icon,
                        HorizontalSpan:new{ width = content_w - 2 * size },
                        ImageWidget:new{ file = star_path, width = size, height = size },
                    }
                else
                    row.mandatory = "\226\152\133"
                end
            end
        end
    end
    return Menu:new{
        title = title, item_table = items, state_w = size + math.ceil(size / 3),
        width = Screen:getWidth(), height = Screen:getHeight(),
    }
end

function AgentCompanion:showModels(tid, after, cur_provider, cur_model, current_options,
                                 cur_interaction, cur_runtime)
    -- Paint-first: ANY cached catalog (memory, then disk) opens the
    -- menu instantly; refreshes run later in the background only
    -- while this menu is still on top. A cold synchronous fetch here
    -- measured 13s on device (2026-12-16) — never block the press.
    local menu
    self._modelsCache = self._modelsCache or {}
    local data = self._modelsCache.data
    if not data then
        local disk_data, disk_at = models_disk_load(self)
        if disk_data then
            data = disk_data
            self._modelsCache = { data = data, at = disk_at or 0 }
        end
    end
    local cache_age = data and (os.time() - (self._modelsCache.at or 0)) or nil
    if not data then
        -- True cold start (nothing cached anywhere): show progress
        -- instead of freezing with no feedback.
        local loading_m = InfoMessage:new{ text = _("Loading models...") }
        UIManager:show(loading_m)
        UIManager:forceRePaint()
        local err
        data, err = http_json("GET", "/api/models", nil, 95)
        UIManager:close(loading_m)
        if not data then
            show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
            return
        end
        self._modelsCache = { data = data, at = os.time() }
        models_disk_save(self, data)
    elseif cache_age and cache_age > 120 and not self._modelsRefreshing then
        -- Delayed background refresh, only while this menu is still
        -- on top: the sync HTTP call blocks the UI thread, so
        -- refreshing right after open froze scrolling and taps.
        self._modelsRefreshing = true
        UIManager:scheduleIn(2.5, function()
            local on_top = false
            local stack = UIManager._window_stack
            if stack and #stack > 0 and stack[#stack].widget == menu then
                on_top = true
            end
            if on_top then
                local d2 = http_json("GET", "/api/models", nil, 95)
                if d2 then
                    self._modelsCache = { data = d2, at = os.time() }
                    models_disk_save(self, d2)
                end
            end
            self._modelsRefreshing = false
        end)
    end
    local items = {}
    local function cancel()
        self:showModels(tid, after, cur_provider, cur_model, current_options, cur_interaction, cur_runtime)
    end
    for idx, m in ipairs(data.models or {}) do
        local is_now = m.provider == cur_provider and m.model == cur_model
        local function edit()
            UIManager:close(menu)
            self:showModelOptions(m, is_now and current_options or nil,
                function(options) self:configureModel(tid, m, options, after, data.models) end, cancel, false)
        end
        if is_now and #model_descriptors(m) > 0 then
            table.insert(items, 1, { text = _("Options (keep model)"), callback = edit })
        end
        local prefix = is_now and "[now] " or ""
        items[#items + 1] = {
            text = prefix .. model_display_label(m, data.models),
            providerModel = m,
            callback = edit,
        }
    end
    items[#items + 1] = {
        text = _("Refresh models"),
        callback = function() refresh_model_catalog(self, menu, cancel) end,
    }
    -- Interaction/runtime modes for an existing thread (T3 dispatch tags).
    local function mode_item(label, action, value, current)
        items[#items + 1] = {
            text = (current == value and "[now] " or "") .. label,
            callback = function()
                UIManager:close(menu)
                if current == value then
                    show_note(_("Already set"))
                    return
                end
                local function do_mode_post()
                do
                    local loading3 = InfoMessage:new{ text = _("Working...") }
                    UIManager:show(loading3)
                    local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/action",
                        "action=" .. form_encode(action) .. "&mode=" .. form_encode(value), 60)
                    UIManager:close(loading3)
                    local msg, is_err = nil, false
                    if resp and resp.ok == false then
                        is_err = true
                        msg = tostring(resp.note or "Done")
                    elseif resp then
                        msg = tostring(resp.note or "Done")
                    else
                        is_err = true
                        msg = _("Action failed: ") .. tostring(rerr)
                    end
                    if after then
                        after()
                    end
                    if is_err then
                        show_error(msg)
                    else
                        show_note(msg)
                    end
                end
                end
                if value == "full-access" then
                    local cmenu2
                    local okc2, merrc2 = pcall(function()
                        cmenu2 = Menu:new{
                            title = _("Enable Full access? The agent can run commands without asking."),
                            item_table = {
                                { text = _("Full access"), callback = function()
                                    UIManager:close(cmenu2, "full")
                                    do_mode_post()
                                end },
                                { text = _("Cancel"), callback = function()
                                    UIManager:close(cmenu2, "full")
                                end },
                            },
                            width = Screen:getWidth(),
                            height = Screen:getHeight(),
                        }
                        UIManager:show(cmenu2, "full")
                    end)
                    if not okc2 then
                        show_error("Menu error: " .. tostring(merrc2))
                    end
                else
                    do_mode_post()
                end
            end,
        }
    end
    if tid and tid ~= "" then
        mode_item(_("Interaction: Default"), "set_interaction_mode", "default", cur_interaction)
        mode_item(_("Interaction: Plan"), "set_interaction_mode", "plan", cur_interaction)
        mode_item(_("Runtime: Supervised"), "set_runtime_mode", "approval-required", cur_runtime)
        mode_item(_("Runtime: Auto-accept edits"), "set_runtime_mode", "auto-accept-edits", cur_runtime)
        mode_item(_("Runtime: Auto"), "set_runtime_mode", "auto", cur_runtime)
        mode_item(_("Runtime: Full access"), "set_runtime_mode", "full-access", cur_runtime)
    end
    items[#items + 1] = {
        text = _("Cancel"),
        callback = function()
            UIManager:close(menu, "full")
        end,
    }
    local ok, merr = pcall(function()
        menu = model_menu(self, _("Pick model"), items)
        UIManager:show(menu, "full")
    end)
    if not ok then
        show_error("Menu error: " .. tostring(merr))
    end
end

function AgentCompanion:showSubagents(children, total)
    local items = {}
    local menu
    for ci, c in ipairs(children or {}) do
        local label = tostring(c.title or c.threadId or "?")
        local meta = {}
        if c.status and c.status ~= "" then
            meta[#meta + 1] = tostring(c.status)
        end
        if c.activity and c.activity ~= "" then
            meta[#meta + 1] = tostring(c.activity)
        end
        if c.ageLabel and c.ageLabel ~= "" then
            meta[#meta + 1] = tostring(c.ageLabel)
        end
        if c.waitingForInput then
            meta[#meta + 1] = "[NEEDS INPUT]"
        end
        if #meta > 0 then
            label = label .. " - " .. table.concat(meta, " - ")
        end
        local ctid = c.threadId
        items[#items + 1] = {
            text = label,
            callback = function()
                UIManager:close(menu)
                -- Parent screen stays until the child fetch succeeds:
                -- render() closes the stale parent after a good fetch,
                -- and a failed fetch leaves the parent screen intact.
                self:showThread(ctid)
            end,
        }
        if c.running then
            local stop_label = _("Stop: ") .. trunc_cp(tostring(c.title or ctid or "?"), 40)
            items[#items + 1] = {
                text = stop_label,
                callback = function()
                    UIManager:close(menu, "full")
                    local loading = InfoMessage:new{ text = _("Stopping...") }
                    UIManager:show(loading)
                    UIManager:forceRePaint()
                    local resp, rerr = http_json("POST", "/api/t/" .. ctid .. "/stop", "", 95)
                    UIManager:close(loading)
                    local msg, is_err = nil, false
                    if resp and resp.ok == false then
                        is_err = true
                        msg = tostring(resp.note or "Stop failed")
                    elseif resp then
                        msg = tostring(resp.note or "Stop requested")
                        for _, cc in ipairs(children) do
                            if cc.threadId == ctid then
                                cc.running = false
                                cc.status = "interrupted"
                            end
                        end
                    else
                        is_err = true
                        msg = _("Stop failed: ") .. tostring(rerr)
                    end
                    self:showSubagents(children, total)
                    if is_err then
                        show_error(msg)
                    else
                        show_note(msg)
                    end
                end,
            }
        end
    end
    if #items == 0 then
        show_error(_("No subagents"))
        return
    end
    total = tonumber(total) or #children
    if total > #children then
        items[#items + 1] = {
            text = _("+ ") .. (total - #children) .. _(" more subagents (not shown)"),
            callback = function()
                show_note(_("Only the ") .. #children .. _(" most recent subagents are shown"))
            end,
        }
    end
    items[#items + 1] = {
        text = _("Cancel"),
        callback = function()
            UIManager:close(menu, "full")
        end,
    }
    local ok, merr = pcall(function()
        menu = Menu:new{
            title = _("Subagents"),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not ok then
        show_error("Menu error: " .. tostring(merr))
    end
end

-- Queued-message controls (T3 queued-run.* dispatch tags): send now,
-- promote-to-steer into the active run, edit, reorder, remove.
function AgentCompanion:showQueue(tid, th, after_fn)
    local runs = th.queuedRuns or {}
    local items = {}
    local menu
    local submenu
    local function post_action(action, extra_body)
        -- R20 cleanup: delegates to post_note. Note: after_fn here
        -- ran UNCONDITIONALLY (even on failure) unlike the other
        -- sites' success-only landing; preserved via the wrapper
        -- returning resp for the caller, landing after regardless.
        local body = "action=" .. form_encode(action) .. (extra_body or "")
        local resp, rerr = post_note(tid, body, nil)
        if after_fn then
            after_fn()
        end
        return resp, rerr
    end
    local function edit_queued(qr)
        local dialog
        local function dtext()
            local okf, fields = pcall(function() return dialog:getFields() end)
            if okf and type(fields) == "table" and type(fields[1]) == "string" then
                return fields[1]
            end
            return ""
        end
        -- Prefill with the FULL queued text (the list label is
        -- truncated); an interrupted edit keeps the typed text as a
        -- per-run draft instead of losing it.
        local edit_key = "queueedit-" .. tostring(qr.runId or "")
        local edit_draft = draft_read(self, edit_key)
        local full_text = tostring(qr.fullText or qr.text or "")
        local function do_submit()
            local txt = dtext()
            if txt ~= "" and not draft_write(self, edit_key, txt) then
                show_error(_("Draft save failed. Edit not submitted."))
                return
            end
            UIManager:close(dialog, "full")
            if txt and txt ~= "" then
                local resp = post_action("queue_edit", "&runId=" .. form_encode(qr.runId or "")
                    .. "&text=" .. form_encode(txt))
                if resp and resp.ok then
                    draft_clear(self, edit_key)
                end
            else
                if edit_draft then
                    draft_clear(self, edit_key)
                end
                self:showQueue(tid, th, after_fn)
                show_note(_("Edit cancelled - empty text"))
            end
        end
        local function do_edit_cancel()
            local txt = dtext()
            local msg
            if txt and txt ~= "" and txt ~= full_text then
                if draft_write(self, edit_key, txt) then
                    msg = _("Draft saved")
                else
                    show_error(_("Draft save failed. Your text is still open."))
                    return
                end
            elseif edit_draft then
                -- Empty or reverted-to-original: stale draft goes.
                draft_clear(self, edit_key)
            end
            UIManager:close(dialog)
            self:showQueue(tid, th, after_fn)
            if msg then show_note(msg) end
        end
        dialog = MultiInputDialog:new{
            title = edit_draft and (_("Edit queued message") .. " [draft]") or _("Edit queued message"),
            fields = {
                { text = edit_draft or full_text, hint = _("Queued message"),
                  label = _("Message") },
            },
            buttons = {
                { { text = _("Cancel"), callback = do_edit_cancel },
                  { text = _("Send"), callback = do_submit, hold_callback = do_submit } },
            },
            enter_callback = do_submit,
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end
    for qi, qr in ipairs(runs) do
        local label = tostring(qr.position or qi) .. ". "
            .. (tostring(qr.text or "") ~= "" and tostring(qr.text) or _("(queued message)"))
        items[#items + 1] = {
            text = trunc_cp(label, 72),
            callback = function()
                UIManager:close(menu)
                local run_id = tostring(qr.runId or "")
                local sitems = {}
                local function sitem(text, fn)
                    sitems[#sitems + 1] = {
                        text = text,
                        callback = function()
                            UIManager:close(submenu, "full")
                            fn()
                        end,
                    }
                end
                sitem(_("Send now"), function()
                    post_action("queue_start", "&runId=" .. form_encode(run_id))
                end)
                if th.activeRunId and th.activeRunId ~= "" then
                    sitem(_("Promote to steer"), function()
                        post_action("queue_promote", "&runId=" .. form_encode(run_id)
                            .. "&targetRunId=" .. form_encode(tostring(th.activeRunId)))
                    end)
                end
                sitem(_("Edit..."), function()
                    edit_queued(qr)
                end)
                if qi > 1 then
                    sitem(_("Move up"), function()
                        post_action("queue_reorder", "&runId=" .. form_encode(run_id)
                            .. "&beforeRunId=" .. form_encode(tostring(runs[qi - 1].runId or "")))
                    end)
                end
                if qi < #runs then
                    sitem(_("Move down"), function()
                        -- beforeRunId = the run AFTER next (swap with
                        -- the next one); when next is last, nil = end,
                        -- which is the same one-step move.
                        local below_id = (runs[qi + 2] and tostring(runs[qi + 2].runId or "")) or ""
                        post_action("queue_reorder", "&runId=" .. form_encode(run_id)
                            .. (below_id ~= "" and "&beforeRunId=" .. form_encode(below_id) or ""))
                    end)
                    sitem(_("Move to end"), function()
                        post_action("queue_reorder", "&runId=" .. form_encode(run_id))
                    end)
                end
                sitem(_("Remove from queue"), function()
                    local rmenu
                    local okr, merrr = pcall(function()
                        rmenu = Menu:new{
                            title = _("Remove this queued message?"),
                            item_table = {
                                { text = _("Remove from queue"), callback = function()
                                    UIManager:close(rmenu, "full")
                                    post_action("queue_cancel", "&runId=" .. form_encode(run_id))
                                end },
                                { text = _("Cancel"), callback = function()
                                    UIManager:close(rmenu)
                                    self:showQueue(tid, th, after_fn)
                                end },
                            },
                            width = Screen:getWidth(),
                            height = Screen:getHeight(),
                        }
                        UIManager:show(rmenu, "full")
                    end)
                    if not okr then
                        show_error("Menu error: " .. tostring(merrr))
                    end
                end)
                sitems[#sitems + 1] = {
                    text = _("Back"),
                    callback = function()
                        UIManager:close(submenu)
                        self:showQueue(tid, th, after_fn)
                    end,
                }
                local oksq, merrsq = pcall(function()
                    submenu = Menu:new{
                        title = _("Queued message"),
                        item_table = sitems,
                        width = Screen:getWidth(),
                        height = Screen:getHeight(),
                    }
                    UIManager:show(submenu, "full")
                end)
                if not oksq then
                    show_error("Menu error: " .. tostring(merrsq))
                end
            end,
        }
    end
    items[#items + 1] = {
        text = _("Cancel"),
        callback = function()
            UIManager:close(menu, "full")
        end,
    }
    local okq, merrq = pcall(function()
        menu = Menu:new{
            title = _("Queued messages"),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not okq then
        show_error("Menu error: " .. tostring(merrq))
    end
end

-- Force stop kills the agent's processes (escape hatch when Stop hangs).
-- Two-step confirm because the action is destructive.
function AgentCompanion:confirmForceStop(tid, after_fn)
    local menu
    local function post_force()
        local loading = InfoMessage:new{ text = _("Force stopping...") }
        UIManager:show(loading)
        UIManager:forceRePaint()
        local resp, rerr = http_json("POST", "/api/t/" .. tid .. "/action", "action=force_stop", 60)
        UIManager:close(loading)
        local msg, is_err = nil, false
        if resp and resp.ok == false then
            is_err = true
            msg = tostring(resp.note or "Force stop failed")
        elseif resp then
            msg = tostring(resp.note or "Force stopped")
        else
            is_err = true
            msg = _("Force stop failed: ") .. tostring(rerr)
        end
        if after_fn then
            after_fn()
        end
        if is_err then
            show_error(msg)
        else
            show_note(msg)
        end
    end
    local items = {
        { text = _("Force stop (kills agent processes)"), callback = function()
            UIManager:close(menu, "full")
            post_force()
        end },
        { text = _("Cancel"), callback = function()
            UIManager:close(menu, "full")
        end },
    }
    local okf2, merrf = pcall(function()
        menu = Menu:new{
            title = _("Agent not responding to Stop? Force stop kills its processes."),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not okf2 then
        show_error("Menu error: " .. tostring(merrf))
    end
end

function AgentCompanion:newThreadFlow(group, project_id)
    if self._ownerAgent and not self._machineChoiceForNew then
        return self._ownerAgent:newThreadFlow(group)
    end
    if self._machines and not self._machineChoiceForNew then
        local items, menu = {}, nil
        for _, machine in ipairs(self._machines) do
            local entry = machine
            items[#items + 1] = { text = entry.name, callback = function()
                UIManager:close(menu)
                local old = self._activeMachine
                if old then old:_closeMachineView() end
                local session = newSession()
                session.path, session.ui, session._machines = self.path, self.ui, self._machines
                session._ownerAgent = self
                session._machineName = entry.name
                session:_loadConnection(entry)
                self._activeMachine = session
                session._machineChoiceForNew = true
                session:newThreadFlow(group)
            end }
        end
        items[#items + 1] = { text = _("Cancel"), callback = function() UIManager:close(menu) end }
        menu = Menu:new{ title = _("New thread on machine"), item_table = items,
            width = Screen:getWidth(), height = Screen:getHeight() }
        UIManager:show(menu, "full")
        return
    end
    self._machineChoiceForNew = nil
    local loading = InfoMessage:new{ text = _("Loading projects...") }
    UIManager:show(loading)
    local data, err = http_json("GET", "/api/projects")
    UIManager:close(loading)
    if not data then
        show_error(_("T3 Kindle: connection failed\n") .. tostring(err))
        self:showThreads()
        return
    end
    local projects = data.projects or {}
    if project_id then
        for i = #projects, 1, -1 do
            if projects[i].projectId ~= project_id then table.remove(projects, i) end
        end
    end
    if #projects == 0 then
        show_error(_("No projects found"))
        return
    end
    local items = {}
    local menu
    for pi, p in ipairs(projects) do
        local pid = p.projectId
        local pname = p.name or ""
        local label = pname
        if p.initials and p.initials ~= "" then
            label = tostring(p.initials) .. " " .. label
        end
        items[#items + 1] = {
            text = label,
            callback = function()
                -- Group destinations have already selected the project.
                if menu then UIManager:close(menu, "full") end
                do
                    local draft_text = ""
                    local function create_thread(selection, options)
                        local loading2 = InfoMessage:new{ text = _("Creating...") }
                        UIManager:show(loading2)
                        UIManager:forceRePaint()
                        local body = "projectId=" .. form_encode(pid)
                            .. "&text=" .. form_encode(draft_text)
                        if selection.provider and selection.model then
                            body = body .. "&provider=" .. form_encode(selection.provider)
                                .. "&model=" .. form_encode(selection.model)
                                .. model_options_form(selection, options)
                        end
                        local resp, rerr = http_json("POST", "/api/threads", body, 95)
                        UIManager:close(loading2)
                        if resp and resp.threadId then
                            draft_clear(self, "newthread-" .. pid)
                            if group then
                                local joined, err = self:fetchJson("POST", "/api/t/" .. resp.threadId .. "/action",
                                    groupBody(group, nil), 60)
                                if not joined or not joined.ok then
                                    self:showThread(resp.threadId)
                                    return show_error(_("Thread created. Group assignment failed: ")
                                        .. tostring((joined and joined.note) or err))
                                end
                            end
                            show_note(tostring(resp.note or "Thread created"))
                            self:showThread(resp.threadId)
                        elseif resp then
                            show_error(tostring(resp.note or "Create failed"))
                        else
                            show_error(_("Create failed: ") .. tostring(rerr))
                        end
                    end
                    local function pick_model()
                        -- Same memory cache as the thread model menu:
                        -- a warm entry opens instantly with no loading
                        -- paint and no fetch.
                        local mdata = self._modelsCache and self._modelsCache.data
                        if not mdata then
                            local disk_data55, disk_at55 = models_disk_load(self)
                            if disk_data55 then
                                mdata = disk_data55
                                self._modelsCache = { data = mdata, at = disk_at55 or 0 }
                            end
                        end
                        if not mdata then
                            local loading3 = InfoMessage:new{ text = _("Loading models...") }
                            UIManager:show(loading3)
                            UIManager:forceRePaint()
                            mdata = http_json("GET", "/api/models", nil, 95)
                            UIManager:close(loading3)
                            if mdata then
                                self._modelsCache = { data = mdata, at = os.time() }
                                models_disk_save(self, mdata)
                            end
                        end
                        local mitems = {}
                        local mmenu
                        local function add_model(model, label)
                            mitems[#mitems + 1] = {
                                text = label, providerModel = model,
                                callback = function()
                                    UIManager:close(mmenu)
                                    self:showModelOptions(model, nil, function(options)
                                        create_thread(model, options)
                                    end, pick_model, true)
                                end,
                            }
                        end
                        add_model({ label = _("Default model") }, _("Default model"))
                        for _, m in ipairs((mdata and mdata.models) or {}) do
                            add_model(m, model_display_label(m, mdata.models))
                        end
                        mitems[#mitems + 1] = {
                            text = _("Refresh models"),
                            callback = function() refresh_model_catalog(self, mmenu, pick_model) end,
                        }
                        mitems[#mitems + 1] = {
                            text = _("Cancel"),
                            callback = function()
                                UIManager:close(mmenu)
                                self:showThreads()
                            end,
                        }
                        local okm, merrm = pcall(function()
                            mmenu = model_menu(self, _("New thread: pick model"), mitems)
                            UIManager:show(mmenu, "full")
                        end)
                        if not okm then
                            show_error("Menu error: " .. tostring(merrm))
                        end
                    end
                    local dialog
                    local saved_new = draft_read(self, "newthread-" .. pid)
                    local function dialog_text_new()
                        local ok_fields, fields = pcall(function()
                            return dialog:getFields()
                        end)
                        if ok_fields and type(fields) == "table"
                            and type(fields[1]) == "string" then
                            return fields[1]
                        end
                        return ""
                    end
                    local function do_next()
                        local txt = dialog_text_new()
                        if txt ~= "" and not draft_write(self, "newthread-" .. pid, txt) then
                            show_error(_("Draft save failed. Your text is still open."))
                            return
                        end
                        UIManager:close(dialog, "full")
                        if txt == "" then
                            show_error(_("Nothing sent: empty message"))
                            self:showThreads()
                            return
                        end
                        draft_text = txt
                        pick_model()
                    end
                    local function do_cancel_new()
                        local txt = dialog_text_new()
                        local msg = nil
                        if txt ~= "" then
                            if not draft_write(self, "newthread-" .. pid, txt) then
                                show_error(_("Draft save failed. Your text is still open."))
                                return
                            end
                            msg = _("Draft saved")
                        elseif saved_new then
                            draft_clear(self, "newthread-" .. pid)
                            msg = _("Draft cleared")
                        end
                        UIManager:close(dialog)
                        self:showThreads()
                        if msg then
                            show_note(msg)
                        end
                    end
                    local function insert_new_skill()
                        local menu, items = nil, {}
                        local catalog = self._command_catalog
                        if not catalog then
                            local remote = http_json("GET", "/api/commands", nil, 8)
                            if type(remote) == "table" and type(remote.items) == "table" then catalog = remote.items; self._command_catalog = catalog end
                        end
                        catalog = (type(catalog) == "table" and #catalog > 0) and catalog or {
                            {name="review", prefix="/"}, {name="unslop", prefix="/"},
                            {name="security-best-practices", prefix="/"}, {name="commit", prefix="/"}, {name="query", prefix="/"}
                        }
                        items[#items + 1] = { text = _("Search skills and commands"), callback = function()
                            UIManager:close(menu)
                            local search
                            search = MultiInputDialog:new{ title = _("Search skills and commands"), fields = {{ text = "", hint = _("Search") }}, buttons = {{
                                { text = _("Cancel"), callback = function() UIManager:close(search) end },
                                { text = _("Search"), callback = function()
                                    local q = (search.input_fields and search.input_fields[1] and search.input_fields[1]:getText() or ""):lower()
                                    UIManager:close(search)
                                    local filtered = {}
                                    for _, entry in ipairs(catalog) do
                                        local label = ((entry.prefix == "$" and "$" or "/") .. entry.name)
                                        if q == "" or (label .. " " .. (entry.description or "")):lower():find(q, 1, true) then filtered[#filtered + 1] = entry end
                                    end
                                    local sm, si = nil, {}
                                    for _, entry in ipairs(filtered) do local value = ((entry.prefix == "$" and "$" or "/") .. entry.name) .. " "; si[#si + 1] = { text = value, callback = function() UIManager:close(sm); dialog.input_fields[1]:setText(value) end } end
                                    si[#si + 1] = { text = _("Cancel"), callback = function() UIManager:close(sm) end }
                                    sm = Menu:new{ title = _("Skills and commands"), item_table = si, width = Screen:getWidth(), height = Screen:getHeight() }; UIManager:show(sm, "full")
                                end },
                            }} }; UIManager:show(search, "full")
                        end }
                        for _, skill in ipairs(catalog) do
                            local value = ((skill.prefix == "$" and "$" or "/") .. skill.name) .. " "
                            items[#items + 1] = { text = value, callback = function()
                                UIManager:close(menu)
                                if dialog.input_fields and dialog.input_fields[1] then dialog.input_fields[1]:setText(value) end
                            end }
                        end
                        items[#items + 1] = { text = _("Cancel"), callback = function() UIManager:close(menu) end }
                        menu = Menu:new{ title = _("Skills and commands"), item_table = items,
                            width = Screen:getWidth(), height = Screen:getHeight() }
                        UIManager:show(menu, "full")
                    end
                    dialog = MultiInputDialog:new{
                        title = saved_new and (_("New thread message") .. " [draft]")
                            or _("New thread message"),
                        fields = {
                            {
                                text = saved_new or "",
                                hint = _("Type your message"),
                                label = _("Message"),
                            },
                        },
                        buttons = {
                            {
                                {
                                    text = _("Cancel"),
                                    id = "close",
                                    callback = do_cancel_new,
                                },
                                {
                                    text = _("Next: model"),
                                    callback = do_next,
                                },
                            },
                            {
                                { text = _("/ Skills and commands"), callback = insert_new_skill },
                            },
                        },
                        enter_callback = do_next,
                    }
                    UIManager:show(dialog)
                    dialog:onShowKeyboard()
                end
            end,
        }
    end
    items[#items + 1] = {
        text = _("Cancel"),
        callback = function()
            UIManager:close(menu)
            self:showThreads()
        end,
    }
    if project_id then return items[1].callback() end
    local ok, merr = pcall(function()
        menu = Menu:new{
            title = _("New thread: pick project"),
            item_table = items,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        }
        UIManager:show(menu, "full")
    end)
    if not ok then
        show_error("Menu error: " .. tostring(merr))
    end
end

return AgentCompanion
end

return newSession()
