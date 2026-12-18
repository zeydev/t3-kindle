# Kindle compatibility

The plugin runs inside KOReader. Choose the KOReader build for your model and firmware using the [upstream installation guide](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices). The same plugin folder works across KOReader builds that supply the required APIs. There is no separate T3 Kindle binary for each processor.

## What has been tested

| Evidence | Coverage |
| --- | --- |
| Prior hardware testing | Paperwhite 5, firmware 5.19.2, portrait. The latest compatibility changes have only been tested offline. |
| Offline Lua fixtures | 600 x 800 with touch, a five-way controller or an increased font scale, 800 x 600 with page keys, 758 x 1024, 1236 x 1648, 1648 x 1236 and 1860 x 2480. |
| Unverified on hardware | Every other model, landscape, physical keys, custom DPI, older KOReader releases, stylus input, color displays and optional network plugins. |
| Unsupported | Stock Kindle software without KOReader, and live use without a network route to the companion. USB file transfer alone does not carry requests. |

The [Kindle device definitions](https://github.com/koreader/koreader/blob/master/frontend/device/kindle/device.lua) cover the keyboard generations, DX, Kindle 4, Touch, Basic, Paperwhite, Voyage, Oasis, Scribe and Colorsoft families. Recognition in KOReader does not guarantee that a particular firmware can launch it or that the device can reach your PC. In particular, a cellular-only Kindle without a usable route to your LAN cannot use the normal Wi-Fi setup.

## Navigation and layout

* On touchscreens, tap a thread, then swipe left or right or tap the side margins to turn pages. Tap Back to return to the list.
* On devices with page keys, use those keys in the list and in a thread. Hardware Back returns to the list or closes the list. KOReader handles key remapping and orientation.
* On a five-way controller, press the center button in the list to open a menu for the current page. Select a thread, search, start a thread or refresh. Inside a thread, use the direction keys and center button to select a footer action, including Message. This is an experimental reading and reply path. Touch-only controls such as swipe actions, inline expansion, model and effort selectors, and some dialogs have no dedicated key equivalent. Keyboard text entry and submission need hardware verification.
* Short screens use single-line thread headings and draft previews. The saved draft keeps its full text. On short or narrow displays, Usage keeps totals, period controls and the paged breakdown while omitting the large chart and summary panels.
* Choose the orientation before opening the plugin. Reopening or refreshing checks the current dimensions and scale. Automatic reflow of an already open screen or modal during rotation is unverified. Very large DPI overrides, many providers, long translated labels and tall action dialogs can still crowd the screen. Splitting oversized Markdown across pages can interrupt formatting.

## What KOReader supplies

* The [framebuffer](https://github.com/koreader/koreader-base/blob/master/ffi/framebuffer.lua) reports the rotated width and height. Its size scale uses the shorter edge relative to 600 pixels and factors in a user DPI override. [Font:getFace](https://github.com/koreader/koreader/blob/master/frontend/ui/font.lua) applies that scale. The plugin still has to budget pixel widths, row heights and space for the composer.
* [Input groups](https://github.com/koreader/koreader/blob/master/frontend/device/input.lua) and [InputContainer](https://github.com/koreader/koreader/blob/master/frontend/ui/widget/container/inputcontainer.lua) deliver gestures and mapped keys. The plugin uses KOReader's Menu and ButtonTable for focusable choices.
* The [plugin loader](https://github.com/koreader/koreader/blob/master/frontend/pluginloader.lua) supplies the plugin path for icons and config.lua. Install the complete folder under `koreader/plugins/`. Drafts and caches use [KOReader's settings directory](https://github.com/koreader/koreader/blob/master/datastorage.lua) under `agentcompanion/`, with a relative fallback for older installations. SimpleUI is optional.
* The plugin uses KOReader's LuaJIT environment, UI widgets, blitbuffer, JSON, LuaSocket HTTP and LTN12. It uses LuaFileSystem to create the settings subdirectory when needed. The companion runs on Windows or macOS. [Mac setup](macos.md) is experimental. Connect Wi-Fi before opening the plugin. The [network manager](https://github.com/koreader/koreader/blob/master/frontend/ui/network/manager.lua) distinguishes local connectivity from Internet access. A LAN connection to the PC is sufficient. The plugin does not turn on Wi-Fi or require a public Internet check.

## Reproduce offline checks

With Python and Lupa installed, run these commands from the repository root.

```sh
python tests/run_lua_tests.py
python tests/run_lua_tests.py --luajit
```

The second command needs Lupa's LuaJIT 2.1 module. Both runs load the real plugin against stubbed KOReader widgets and HTTP responses, with temporary configuration and storage. The fixtures check page traversal, screen reuse, key callbacks, long prompts and approximate layout bounds. They cannot validate real font shaping, focus dispatch, e-ink refresh, device memory, Wi-Fi, suspend or firmware behavior.
