# Start here if you don't have KOReader

[KOReader](https://koreader.rocks/) is a separate reading app. T3 Kindle adds a menu item inside that app. The desktop installer only sets up T3 Kindle. It cannot prepare a stock Kindle or install KOReader for you.

## 1. Check what you already have

- **You can open KOReader and see its file browser or a book.** Skip to [installing T3 Kindle](../README.md#install).
- **Your Kindle is already set up for third-party software.** Follow the [official Kindle installation guide](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices) for your firmware and launcher.
- **You only use the standard Amazon interface.** Find the model and firmware under Settings > Device Options > Device Info. Menu names vary. Check the requirements at the start of the [KOReader Kindle guide](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices) before downloading anything. KOReader requires a compatible jailbroken Kindle. If your combination is unsupported, stop here.

## 2. Install and open KOReader

Back up your personal documents before changing the Kindle. Keep the official installation guide open. The package and the way you launch it depend on the device and firmware.

1. Choose the installation method that matches your existing launcher. If it handles KOReader downloads, follow that method in the guide.
2. For a manual install, use the guide's package table to select the correct [KOReader release](https://github.com/koreader/koreader/releases/latest). Keep the supplied folder structure. The **USB root** means the top level of Kindle storage, where you see `documents`. The `koreader` folder belongs beside `documents`.
3. Eject the Kindle and open KOReader using the launcher for your setup. A file browser is a successful first launch. You don't need to import a book or create a KOReader account.
4. Exit KOReader through its menu before copying plugins. Return to [Install](../README.md#install).

## 3. Find the plugin folder

Connect with a USB cable that supports data. On a Mac, check Finder under Locations and follow [Mac setup](macos.md). In Windows File Explorer, open **This PC** and look for the Kindle.

| What Windows shows | What to do |
| --- | --- |
| A drive letter such as `E:` | The installer looks for `E:\koreader\reader.lua`. Confirm the correct drive when prompted. |
| A portable device with Internal Storage | Use the manual transfer option below. Windows may show the Kindle without assigning a drive letter. |
| No device | Try another cable or USB port. Check that the Kindle is awake and available for file transfer. |

### Manual transfer

When the installer offers to prepare a private transfer folder, choose **Y**. It opens `kindle-transfer` on the PC. Copy **only** the `agentcompanion.koplugin` folder into the Kindle's `koreader/plugins/` directory. If you already have a custom `config.lua`, keep your existing file when updating.

```text
Kindle storage/
  documents/
  koreader/
    reader.lua
    plugins/
      agentcompanion.koplugin/
        _meta.lua
        main.lua
        config.lua
        icons/
```

Do not copy the whole PC installation to the Kindle. The transfer folder contains the private Kindle connection URL. Keep it out of cloud shares and delete the PC transfer copy after installation if you no longer need it.

## 4. Open T3 Kindle for the first time

1. Safely eject and disconnect USB. Connect the Kindle to Wi-Fi and reopen KOReader. For Tailscale, enable the VPN on both devices. They can use different networks. For direct LAN, connect both devices to the same trusted home network.
2. On a touchscreen, tap near the top center or swipe down from the top to reveal the menu. On a button-only device, try its menu key. See the [KOReader user guide](https://koreader.rocks/user_guide/) for navigation and custom tap zones.
3. Open the **Tools** tab and choose **T3 Kindle**. The separate **T3 Kindle - Provider icons** entry is an offline gallery.
4. Tap **Refresh**. Open a familiar conversation and use the left and right margins to turn pages. **Back** returns to the thread list. **Close** returns to KOReader.
5. To send a follow-up, tap **Message**, type, then choose **Send**. This submits a real prompt to the PC. Reading a reply is enough to check the installation.

If the menu entry is missing, check the folder tree above. In particular, check for a second nested `agentcompanion.koplugin` folder, an accidentally disabled plugin or a file named `config.lua.txt`. Fully exit and relaunch KOReader after copying files. If the menu opens but the list stays offline, use [connection troubleshooting](../README.md#troubleshooting).

[Kindle compatibility and button controls](kindle-compatibility.md) · [Using T3 Kindle](guide.md)

[Learn the gestures](guide.md#gestures-and-thread-actions) for turning pages and managing threads. You can also open **Tools > T3 Kindle - Gestures** offline.
