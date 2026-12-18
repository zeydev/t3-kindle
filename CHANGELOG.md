# Changelog

All notable changes to T3 Kindle. Earlier versions were private builds.

## 1.2.0

- Add an experimental Mac installer, per-user login agent and USB transfer support.
- Swipe left on a thread for actions or inside a conversation for the next page. See Tools > T3 Kindle - Gestures for help.
- Verify Tailscale firewall rules with both CIDR and Windows dotted subnet masks.
- Update both the desktop companion and KOReader plugin together. Remote requests now require the authorization header.
- Select one PC address. Prefer Tailscale, require consent for unencrypted LAN and restrict the Windows firewall rule.
- Disable automatic device tests on startup, limit diagnostic output and add privacy and recovery instructions.

## [1.1.0] - 2026-12-18

- Added a guided Windows installation, USB transfer, diagnostics, session renewal, update and uninstall commands.
- Added a first-time KOReader walkthrough and a manual transfer path for portable devices.
- Adapted layouts to smaller screens, landscape and DPI changes. Added page-key navigation and experimental five-way controls. These changes have offline coverage only.

- Added provider-specific model controls, favorite stars and a provider icon gallery.
- Updated the Kindle composer, thread headings and sidebar status icons. Waiting tasks stay under Working, and Done clears when the reply is opened.
- Added cached message search, profile-specific drafts and more reliable Windows startup checks.
- Added a photo guide, scoped session instructions and read-only checks for a running companion.

## [1.0.0] - 2026-12-18

Initial private build. Operate T3 Code agents from a jailbroken Kindle
Paperwhite (KOReader) over Wi-Fi or Tailscale.

### Added

- Thread list with T3 shelf organization (pinned / working / snoozed /
  settled / archived), per-chat project + time/status, provider icons.
- Thread view: prompt bubbles, collapsed "Worked for Xs" folds with
  failed-step breakout, final answers, book-style paging (edge taps +
  swipes), top-edge swipe for the KOReader main menu.
- Live sync: sidebar hash gate (no e-ink flash on unchanged polls),
  thread live-tail with header-only fast path, paint-first opens.
- Send/stop, pin/settle/snooze/wake/archive, queue controls, fork,
  model/provider/effort switching with human-readable names,
  subagent lists, approvals and questions answerable from the Kindle.
- Usage screen: per-provider patterned chart, cost/token totals,
  limits with remaining-percent bars, per-model drill-in.
- `setup.ps1` one-shot PC installer (token, firewall, logon launcher,
  Kindle config line).

### Fixed (R19 QA + DeepSeek audits)

- Pooled WebSocket serialized; CLI timeout is one shared deadline;
  busy-vs-timeout reported honestly (no false "may have been delivered").
- Usage chart priced per-model (chart reconciles with totals);
  failed scans never persisted as fresh zeros; no schema-less disk primes.
- Thread widget leak on Back→open-other-thread; reuse-after-close
  guarded; duplicate thread poll on wake fixed.
- Good-base latching only on decoded JSON; stale latch forgotten on
  401 so config bases still get tried.
- Snooze countdown and sub-minute "Working Ns" tick in the sidebar hash.
- Brief→full cold open can no longer strand on a fake empty page.
- `itemsTruncated` shown as a visible notice; exactly-1000 not flagged.

### Changed (R20 cleanup)

- Single block-geometry table for height pricing; button-row probes
  measure for real (no frozen constants).
- Shared `post_note`, `_loads_dict`, `_settled_of`, `_summarize_memo`,
  `_invalidate_mutation`, `_ro()` helpers; dead code removed.
