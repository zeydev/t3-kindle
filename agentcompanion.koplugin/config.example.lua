-- Copy to config.lua on the Kindle and fill in your PC's address + token.
-- LAN example:
return {
    -- Optional: change profile if switching T3 accounts on the same endpoint.
    -- profile = "personal",
    -- Optional: other addresses for this same PC and account only.
    -- fallback_urls = { "http://192.168.0.50:8765/YOUR_TOKEN_HERE" },
    base_url = "http://192.168.1.50:8765/YOUR_TOKEN_HERE",
}
-- Tailscale example (KOReader Tailscale plugin, userspace proxy):
-- return {
--     base_url = "http://100.x.x.x:8765/YOUR_TOKEN_HERE",
--     proxy = "http://127.0.0.1:1056",
-- }
