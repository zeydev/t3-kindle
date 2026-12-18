# Privacy

## Where information goes

The plugin contacts the companion you configure. The companion reads local T3 Code data and uses its CLI and WebSocket interface. Messages and agent actions go through your existing T3 Code setup, including any configured model providers and tools. Their policies and account settings still apply. T3 Kindle has no separate analytics service or developer account.

## What remains on disk

| Location | Contents |
| --- | --- |
| PC installation folder | token.txt is the long-lived Kindle key. t3_bearer.txt holds the scoped T3 session. listen-ip.txt records the selected PC address. Guard logs contain startup information. |
| Kindle plugin folder | config.lua includes the PC address and Kindle key. The plugin separates the key from the address for API requests. |
| koreader/settings/agentcompanion/ | Drafts and cached views, including thread metadata, models and usage. Switching profiles does not erase older files. |
| USB transfer folder and backups | Copies of the plugin may include the key, even after the plugin is disabled. |

Treat these files as private. They are not encrypted by this project. Avoid shared or cloud-synced installation folders. Manual setup can print the key. Close the terminal afterward. Redact screenshots, including provider details, usage, names and project paths. [Uninstall](docs/guide.md#remove-t3-kindle) preserves data by default.

## Lost device or exposed credentials

1. Disconnect the PC from the network or block the companion port. On Mac choose Uninstall in T3 Kindle.command. On Windows run Uninstall.cmd from its original folder to stop the service, disable Startup and remove owned firewall rules. If you use Tailscale, remove the lost device from your tailnet.
2. In T3 Code, review active sessions with `t3 auth session list`. Use `t3 auth session revoke --help` to revoke the affected sessions. Review recent agent activity and approvals. Session renewal alone leaves the Kindle key intact and local data can remain accessible.
3. With the companion stopped, remove only this installation's token.txt and the affected t3_bearer.txt. Remove exposed transfer copies. Keep unrelated installations intact.
4. Run Install again from the Mac menu or Install.cmd on Windows to generate a new Kindle key and issue a fresh session. Update all trusted devices. Accept replacement of generated settings or replace the key yourself in custom configurations. Check for a changed address, too.
5. Run **Check-Setup.cmd** on Windows or choose **Check setup** in **T3 Kindle.command** on Mac. Eject and refresh a trusted device. If you still possess a device with the old configuration, confirm it receives a token rejection before updating it. An offline cached list is not evidence of access. Wipe local drafts and cached views separately when retiring a device.
