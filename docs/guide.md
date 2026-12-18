# T3 Kindle guide

[Installation](../README.md#install) · [Tailscale](../TAILSCALE-SETUP.md) · [Troubleshooting](../README.md#troubleshooting)

## Gestures and thread actions

**In the thread list**, swipe left across a title to reveal actions. Nothing changes until you tap a button. Swipe right or tap the same row to close it. Press and hold the row for the full menu.

| Action | What happens |
| --- | --- |
| Settle | Move a finished conversation to Settled. Stop an active run first. Use **Unsettle** to bring it back. |
| Snooze | Hide it for an hour, until tonight, until tomorrow or indefinitely. Tap **Wake now** to bring it back early. |
| Archive | Move it to Archived. Swipe left on the archived row and tap **Unarchive** to restore it. |

**Inside a conversation**, swipe left to read the next page or swipe right to reread the previous one. Tapping the right or left edge does the same thing. If you open at the latest reply, swipe right to see earlier messages. Swipe down from the very top to open KOReader's menu.

For a reminder without Wi-Fi, open **Tools > T3 Kindle - Gestures**. On supported button-only devices, use the page keys to turn pages.

## Work with threads

Open **Tools > T3 Kindle** or use the SimpleUI quick action. The sidebar can display cached threads before the PC responds. Tap **Refresh** to check for changes.

| Status | Meaning |
| --- | --- |
| Working | The agent is running. The timer shows elapsed time. |
| Waiting | The agent is waiting on another task. It stays in the Working section. |
| Approval or Needs input | Open the request to review an action or answer a question. |
| Done | A successful run finished after your last visit. Opening the reply clears the label. |
| Queued | A prompt is waiting to run. |
| Failed, Limited or Stopped | Check the thread for an error, a provider usage limit or an interrupted run. |

Use **Search threads** to find a title, project, model or message. A first search through a large history can take longer while the PC builds its in-memory index.

Inside a thread, page through longer replies and tap a folded activity entry for details. Tap **Message** to compose a follow-up. For a new conversation, choose **New**, select a project, write the prompt and choose a model. **Start and send** submits the prompt to T3 Code.

## Choose a model

Tap the model name in the bottom bar to switch models. Tap the effort level beside it to change reasoning effort when available. Use **Options (keep model)** for additional controls. **Apply** saves staged changes, **Cancel** discards them and **Default** removes an override.

The picker follows T3 Code's model order, favorites and visibility settings. Available options vary by provider instance and model. For example, a supported Codex model can offer Persistent as a reasoning choice and Fast as a service tier. Fast can increase usage.

After changing desktop preferences, use **Refresh models**. If the connection to T3 Code fails, recent models may still appear without their options. Reconnect before changing settings.

Open **Tools > T3 Kindle - Provider icons** to inspect the artwork offline without starting a conversation. Provider marks come from T3 Code and the [ACP Registry](https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json). An icon in the gallery does not mean the provider is installed or signed in. Unknown providers use a fallback icon.

## Usage

**Usage** shows token totals, cost estimates and remaining provider limits. Select a time range for the charts. An API cost estimate may differ from your subscription bill. Some models have no pricing information.

## Drafts and cached data

The Kindle stores drafts and cached views in `koreader/settings/agentcompanion/`. Treat those files as private. A new URL or token selects a separate set of files. If two accounts share an endpoint, give them distinct `profile` values in [config.lua](../agentcompanion.koplugin/config.example.lua). Use `fallback_urls` only for addresses of the same PC and account.

Older unprefixed `draft-*.txt` files stay on disk. To recover one, open the file and copy the text into the intended chat. The plugin never assigns old drafts to a new profile automatically.

## Renew the PC session

On Mac, open [T3 Kindle.command](macos.md) and choose **Renew session**.

On Windows, open T3 Code and run **Renew-Session.cmd** in your installation folder. Confirm the request for a 30-day session. The wizard checks that T3 returns its provider configuration before replacing `t3_bearer.txt`. If validation fails, the old file stays in place. The session grants thread read and operation permissions and diagnostic read access.

Renewal leaves `token.txt` and your Kindle configuration unchanged. It does not revoke old sessions. To review active sessions, use `t3 auth session list`. See `t3 auth session revoke --help` for revoking a specific session. If the CLI is outside your PATH, use `& "$HOME\.t3\bin\t3.cmd"` in PowerShell for the default profile.

## Update an installation

1. Back up `token.txt`, `t3_bearer.txt` and the Kindle's `config.lua` privately. Let current transfers finish.
2. Download the [latest ZIP](https://github.com/zeydev/t3-kindle/releases/latest/download/T3-Kindle.zip). [Verify the download](../SECURITY.md#verify-the-download), then merge the contents into the existing folder. On Mac, avoid replacing the entire folder in Finder. The ZIP excludes your private settings. Check that you have one installation folder, without a nested copy.
3. Open T3 Code. Exit KOReader and connect the Kindle. On Mac, choose **Update** in **T3 Kindle.command**. On Windows, run **Update.cmd** from the installation folder. It restarts this installation's companion. On Windows, if the older guard doesn't respond to the stop request, sign out of Windows and back in, reopen T3 Code and retry the update.
4. Confirm the correct USB drive or [transfer manually](koreader.md#manual-transfer). Eject, restart KOReader and refresh the sidebar.

The wizard preserves custom configurations. For an installer-generated configuration, it offers to replace an outdated address or token. If your address changes often, consider reserving your PC's LAN address in your router. For custom setups, check your own configuration. If the address changes, run **Install.cmd** on Windows or choose **Install** in **T3 Kindle.command** on Mac.

## Remove T3 Kindle

On Mac, open **T3 Kindle.command** in the original folder and choose **Uninstall** to remove the login agent.

On Windows, run **Uninstall.cmd** from the original folder. Confirm the stop request and removal of this installation's Startup shortcut. Choose whether to remove firewall rules owned by this installer. Existing rules without the installer label are left in place. Review those separately in Windows Firewall.

With the correct USB drive selected, you can disable the plugin by renaming its directory. This keeps its configuration on the device. For portable devices, exit KOReader and move `agentcompanion.koplugin` out of `koreader/plugins/` manually. Restart KOReader to confirm it is gone.

For complete removal, revoke the specific T3 Kindle session, then remove the disabled plugin folder, private transfer copies and PC installation folder. Only delete `koreader/settings/agentcompanion/` if you no longer need its drafts and cached views. These steps leave KOReader and T3 Code installed.

## Development

| Path | Purpose |
| --- | --- |
| [companion.py](../companion.py) | HTTP server, local T3 database reads, CLI and WebSocket actions |
| [installer.py](../installer.py) | Guided setup, diagnostics, renewal and USB transfer |
| [setup.ps1](../setup.ps1) | Startup shortcut, Kindle token and connectivity check |
| [companion-guard.ps1](../companion-guard.ps1) | Windows process supervision |
| [main.lua](../agentcompanion.koplugin/main.lua) | KOReader interface, paging, local storage and polling |

The bridge looks for the executable recorded by the desktop CLI launcher, then checks the default Windows program folders. For custom installs set the Windows user variable `T3CODE_DESKTOP_EXE` to the full path of the trusted desktop executable. The companion expects its bundled `resources/server.asar`. Set `T3CODE_HOME` for a nondefault T3 profile or `KINDLE_COMPANION_PORT` for a nondefault companion port. Use persistent user variables so Startup inherits them. Changes to T3's local database schema or CLI may require a companion update.

Run these offline checks in the repository root on Windows. The setup test runs the launchers and a local test server in a temporary folder. It redirects the Startup shortcut to that folder and leaves firewall settings alone. The plugin test uses [uv](https://docs.astral.sh/uv/) to run Lua through Lupa.

```powershell
py tests\test_mac_setup.py
py tests\test_firewall.py
py tests\test_security.py
py tests\test_reliability.py
py tests\test_model_options.py
py tests\test_provider_icons.py
py tests\test_setup.py
py tests\test_installer.py
uv run --with lupa python tests\run_lua_tests.py
uv run --with lupa python tests\run_lua_tests.py --luajit
```

For a running companion, `py tests\test_smoke.py --install C:\kindle-companion` uses only GET requests. Replace the path with your installation folder.

> [!WARNING]
> The source-only legacy suite `tests/test_companion.py` requires a disposable environment and explicit fixture IDs. It can send prompts, stop runs, rename threads and change settings.
