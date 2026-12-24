<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/wordmark-dark.png">
    <img src="docs/images/wordmark-light.png" alt="T3 kindle" width="228">
  </picture>
</h1>

<p align="center"><strong>Read coding agent replies and send follow-ups from your Kindle.</strong></p>
<p align="center">
  <a href="#install">Install</a> ·
  <a href="docs/koreader.md">New to KOReader?</a> ·
  <a href="#on-the-kindle">Photos</a> ·
  <a href="TAILSCALE-SETUP.md">Away from home</a> ·
  <a href="#quick-gestures">Gestures</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

![A Kindle and T3 Code on Windows showing the same waterfall design discussion](docs/images/cover.png)

T3 Kindle is an unofficial [KOReader](https://koreader.rocks/) plugin for [T3 Code](https://t3.codes/). Leave a task running on your PC, pick up your Kindle and page through the answer. If an agent asks a question or needs approval, you can respond from the same thread.

Your Windows PC or Mac runs the agents. A small Python companion reads the local T3 thread history and sends actions to T3 Code. Keep the PC awake and T3 Code open while you use the Kindle.

## On the Kindle

Click any photo to see it at full size.

| Read a reply | Send a follow-up |
| :---: | :---: |
| [<img src="docs/images/conversation.jpg" width="400" alt="A paginated reply with headings and bullets">](docs/images/conversation.jpg) | [<img src="docs/images/message-composer.jpg" width="400" alt="An unsent message above the Kindle keyboard">](docs/images/message-composer.jpg) |
| **Browse threads** | **Choose a model** |
| [<img src="docs/images/offline-thread-list.jpg" width="400" alt="Cached threads offline with unread replies marked Done">](docs/images/offline-thread-list.jpg) | [<img src="docs/images/model-picker.jpg" width="400" alt="Model picker with provider icons and starred favorites">](docs/images/model-picker.jpg) |
| **Track token usage** | **Check provider limits** |
| [<img src="docs/images/token-usage.jpg" width="400" alt="Daily token usage by provider over 30 days">](docs/images/token-usage.jpg) | [<img src="docs/images/provider-limits.jpg" width="400" alt="Session and weekly allowances remaining">](docs/images/provider-limits.jpg) |

- **Find a thread.** Search titles and messages, pin a conversation or snooze it until later. Working includes agents waiting on another task. Done marks a completed reply you haven't opened.
- **Follow a run.** Expand activity, check subagents, answer questions, review approvals or stop a run. Sending a message can start real work on the PC.
- **Change models.** Tap the model name or the effort level beside it. The available controls depend on the provider and model configured in T3 Code.

## Install

**New to KOReader?** [Start with the Kindle guide](docs/koreader.md). It explains how to check compatibility, install the right KOReader build and find the Tools menu. T3 Kindle requires a Kindle that can already run KOReader.

**Already using KOReader?** [Download T3-Kindle.zip](https://github.com/zeydev/t3-kindle/releases/latest/download/T3-Kindle.zip) · [Release notes](https://github.com/zeydev/t3-kindle/releases/latest) · [Manual Windows setup](docs/manual-install.md)

Under **Assets**, choose **T3-Kindle.zip** and **T3-Kindle.zip.sha256**. Skip GitHub's automatic **Source code (zip)** download.

You'll need Windows or macOS running [T3 Code](https://t3.codes/) with [Python 3.11 or newer](https://www.python.org/downloads/), a USB data cable and a Wi-Fi connection. The Paperwhite 5 is the only model previously tested on hardware. See [other Kindle models and offline tests](docs/kindle-compatibility.md).

> [!IMPORTANT]
> Set up [Tailscale](TAILSCALE-SETUP.md) first for encrypted access. Direct LAN mode sends your Kindle token and conversations over unencrypted HTTP. Only opt in on a trusted home network. On Windows, use a Private network profile. Anyone with the token and network access can operate agents. Never forward port 8765 to the internet.
>
> [Verify your download](SECURITY.md#verify-the-download) before running it. Upgrading from 1.1 or older? Update the desktop companion and Kindle plugin together. Earlier plugins cannot authenticate remotely with this build.

### Mac (experimental)

Move the extracted folder to your home folder, open T3 Code, then double-click **T3 Kindle.command** and choose **1) Install**. Use the same menu for updates, checks and removal. [Mac setup and troubleshooting](docs/macos.md). Tested with simulated Mac services only.

### Windows

1. **Prepare the PC.** Open T3 Code and confirm you can view your threads. Enter `%LOCALAPPDATA%` in the File Explorer address bar, create a private folder named `T3-Kindle` there and extract the ZIP into it. Keep the folder there because Windows starts the companion from it at sign-in.
2. **Connect the Kindle.** Exit KOReader and plug the Kindle into the PC. Double-click **Install.cmd** in the extracted folder as your usual Windows user.
3. **Follow the prompts.** Confirm the installation folder and your Kindle drive. On first use, approve a 30-day T3 session. Windows may request administrator permission for the firewall. Keep the recommended Tailscale connection or explicitly select trusted LAN. If there's no drive letter, choose [manual USB transfer](docs/koreader.md#manual-transfer).
4. **Check the connection.** Eject the Kindle, start KOReader and enable Tailscale or join the same trusted Wi-Fi. Open **Tools > T3 Kindle**, tap **Refresh** and open a familiar thread. No test prompt is needed.

<details>
<summary>Prefer help from a coding agent? Copy this prompt.</summary>

```text
Help me install T3 Kindle from https://github.com/zeydev/t3-kindle.
Read the README and docs/koreader.md first. Check whether I have a
compatible Kindle running KOReader, Windows or macOS, Python and T3 Code.
Help me verify T3-Kindle.zip against its release checksum. On Windows,
use Install.cmd and then Check-Setup.cmd. On Mac, follow docs/macos.md
and use T3 Kindle.command for Install and then Check setup. Ask me before
creating credentials, changing login items or firewall rules, or copying
files to a device. Keep existing settings. Never print private URLs,
tokens or thread content.
Do not send a prompt, change a thread or modify Kindle firmware.
```

The agent needs access to the repository. You can also give it the extracted release folder.

</details>

## Multiple computers

[Combine multiple computers](docs/guide.md#switch-computers) in one thread list. Each row shows its computer's name, and you can filter the list to one computer from inside a thread. Each computer keeps its own threads, drafts and caches. Use T3 Code on the desktop to move a conversation.

## Quick gestures

| Where you are | Swipe left | Swipe right |
| --- | --- | --- |
| On a thread in the list | Show **Settle**, **Snooze** and **Archive** | Hide the actions |
| Inside a conversation | Next page | Previous page |

Tap a thread to open it or hold it for more options. While reading, you can also tap the right edge to go forward or the left edge to go back. Open **Tools > T3 Kindle - Gestures** for an offline reminder. [More controls](docs/guide.md#gestures-and-thread-actions)

## Preview linked files

Tap a local file link in an assistant reply. HTML has two views. Website
preserves the static layout and Reader reflows text for the screen.
See [file previews](docs/file-previews.md) for optional host dependencies,
supported formats and access limits.

## Maintain your installation

On macOS, reopen **T3 Kindle.command** and select the matching action. The launchers below are for Windows.

| Double-click | When to use it |
| --- | --- |
| **Check-Setup.cmd** | Check T3 access, the companion, firewall rule and a connected Kindle drive. |
| **Renew-Session.cmd** | Renew the PC session after 30 days without changing the Kindle token. |
| **Update.cmd** | After extracting the new release over your existing folder, restart the companion and update the plugin. |
| **Install.cmd** | Repair a changed Wi-Fi address in an installer-generated configuration. |
| **Uninstall.cmd** | Stop automatic startup and optionally disable the USB plugin. [Full removal instructions](docs/guide.md#remove-t3-kindle). |

## Troubleshooting

| What you see | What to check |
| --- | --- |
| No T3 Kindle menu | Check the [folder layout](docs/koreader.md#manual-transfer) and restart KOReader. |
| Offline or connection failed | Wake the computer and open T3 Code. Run **Check-Setup.cmd** on Windows or choose **Check setup** in **T3 Kindle.command** on Mac. Check that both devices can reach each other over Tailscale or your home network. A cached list can appear offline. |
| Threads load but actions fail | Check your T3 profile and [renew the PC session](docs/guide.md#renew-the-pc-session). |
| Missing model settings | Check the provider in T3 Code, then tap **Refresh models** on the Kindle. |
| Old version still running | Follow the [update steps](docs/guide.md#update-an-installation), including the first upgrade from an older guard. |

For security concerns, [report privately](SECURITY.md). For general help, [open an issue](https://github.com/zeydev/t3-kindle/issues) with your Kindle model, KOReader and T3 Code versions, and the step that failed. Remove private URLs, tokens and thread content from logs or photos.

## More information

- [Everyday controls, drafts and updates](docs/guide.md)
- [Tailscale setup](TAILSCALE-SETUP.md)
- [Developer notes and safe tests](docs/guide.md#development)
- [Privacy and device recovery](PRIVACY.md)
- [Security and download verification](SECURITY.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)
- [MIT license](LICENSE)

Maintained by [zeydev](https://github.com/zeydev). T3 Kindle is an independent project. The header pairs the T3 mark with the lowercase [Kindle wordmark](https://commons.wikimedia.org/wiki/File:Amazon_Kindle_logo.svg). Product names and logos belong to their respective owners.
