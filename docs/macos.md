# T3 Kindle on Mac

Experimental. The installer has automated coverage with simulated Mac services. Real Mac hardware and login permissions still need testing.

## Verify the ZIP

Download [T3-Kindle.zip and its checksum](https://github.com/zeydev/t3-kindle/releases/latest) into Downloads. If Safari expanded the download automatically, keep or download the original ZIP too. In Terminal run the following.

~~~sh
cd ~/Downloads
shasum -a 256 -c T3-Kindle.zip.sha256
~~~

Continue only if the output says T3-Kindle.zip is OK.

## Install

1. Open [T3 Code](https://t3.codes/) and confirm your conversations are visible. Install [Python 3.11 or newer](https://www.python.org/downloads/macos/). The companion uses the [desktop CLI launcher](https://github.com/pingdotgg/t3code/blob/main/apps/desktop/src/app/DesktopCliShim.ts) at ~/.t3/bin/t3.
2. Extract the archive. In Finder, press Shift-Command-H and move the whole folder there. Name it T3-Kindle. Leave it there so the login agent can start after a reboot. Avoid Downloads, Desktop, Documents and shared or synced folders.
3. For encrypted access, [connect Tailscale](../TAILSCALE-SETUP.md) on both devices first. Quit KOReader and connect your Kindle with a USB data cable.
4. Double-click **T3 Kindle.command** and choose **1) Install**. If macOS blocks it, review [Apple's instructions](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac) and verify the download first. If the file lost its executable bit, open Terminal and run the following.

~~~sh
cd ~/T3-Kindle
/bin/bash "T3 Kindle.command"
~~~

5. Confirm your network and Kindle volume. The wizard asks before issuing a 30-day T3 session. If Finder shows no Kindle volume, choose manual transfer. Use an MTP-compatible transfer app if needed. Copy only the generated agentcompanion.koplugin folder into koreader/plugins. Keep the transfer copy private.
6. Eject the Kindle. Open KOReader, enable Tailscale if selected, then open **Tools > T3 Kindle** and tap **Refresh**. Check for a fresh update. A cached thread list can appear offline.

## Manage the companion

Reopen **T3 Kindle.command** for **Check setup**, **Renew session** or **Uninstall**. To update, back up your private files, merge the new archive contents into the same folder without deleting token.txt or t3_bearer.txt, then choose **Update**. Update the Kindle plugin at the same time.

The user login agent lives at ~/Library/LaunchAgents/dev.zey.t3-kindle.plist. Uninstall stops this agent and removes its login entry. It preserves credentials and cached data. See [privacy and recovery](../PRIVACY.md).

If the Kindle cannot connect, keep the Mac awake and check the selected address. Review Local Network access and Firewall in System Settings. The installer does not change firewall rules. Direct LAN uses clear text and should only be used on trusted home Wi-Fi. If the Tailscale option is missing, check that the Tailscale CLI works with **tailscale ip -4** and restart the installer. Cancel if you do not want LAN mode.
