# Use T3 Kindle away from home

You can use the [encrypted Tailscale connection](https://tailscale.com/docs/concepts/tailscale-encryption) from the start. No LAN installation is required. The PC must stay awake and connected.

## Connect both devices

1. Install Tailscale on [Windows](https://tailscale.com/download/windows) or [Mac](https://tailscale.com/download/mac) and sign in. Copy the PC's Tailscale IPv4 address, usually in the `100.x.x.x` range.
2. Restrict access to your PC and companion port to the intended devices in your tailnet policy.
3. Install the [KOReader Tailscale plugin](https://github.com/victoria-riley-barnett/koreader-tailscale) on the Kindle. Extract the release so `tailscale.koplugin` sits alongside `agentcompanion.koplugin` in `koreader/plugins/`. Restart KOReader.
4. In KOReader, open **Network > Tailscale VPN > Plugin config > Install/Update Tailscale**. Complete sign-in on the same tailnet, then enable Tailscale. The companion uses the userspace proxy on port 1056.

5. Follow the [install steps](README.md#install). On Mac, choose Install in **T3 Kindle.command** and verify the connection with **Check setup**. The firewall script is Windows-only. Leave the LAN override off. On Windows, approve the scoped firewall rule. Run Check-Setup.cmd and review any older rules Windows still allows. Setup replaces only rules owned by this installation.

## Manual configuration

Skip this if setup generated your Tailscale configuration. Otherwise, after selecting the Tailscale address on your computer, replace the contents of `agentcompanion.koplugin/config.lua` with the following, substituting the PC's Tailscale address and your existing Kindle token from `token.txt`.

```lua
return {
    base_url = "http://<PC-TAILNET-IP>:8765/<KINDLE-TOKEN>",
    proxy = "http://127.0.0.1:1056",
}
```

The proxy address points to the Kindle itself. The PC address goes in `base_url`. If you changed the companion port, replace 8765 too.

Restart KOReader, open **Tools > T3 Kindle** and tap **Refresh**. To verify remote access, try a phone hotspot instead of your home Wi-Fi. Check for a fresh thread update, since the sidebar can show a cached list while offline.

If refresh fails, check that both devices are online in Tailscale, the Kindle proxy is listening on port 1056 and the tailnet allows the Kindle to reach the PC's companion port. The plugin will not retry directly when the proxy fails. To switch to LAN, run **Install.cmd** on Windows or choose **Install** in **T3 Kindle.command** on Mac. Accept clear text only on trusted home Wi-Fi and replace the generated configuration. On Windows, use a Private network profile. For custom configurations, change the IP and remove the proxy line. Restart KOReader.

Changing the URL switches the local draft and cache location. See [drafts and cached data](docs/guide.md#drafts-and-cached-data).
