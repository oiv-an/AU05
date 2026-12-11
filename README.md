# AU05 — menu-bar companion for Ulanzi Vibe Key AU05

A tiny native macOS menu-bar app that replaces Ulanzi Studio for the **Ulanzi Vibe Key AU05** remote
(USB dongle `0xFFF1:0x00DD`). No Ulanzi software or libraries needed.

- Shows which control was pressed right in the menu bar (`K1 🎙`, `K2 ✓`, `K3 ✕`, `Knob ↻/↺`).
- Menu-bar icon of the remote with battery percent next to it (⚡ charging, ⚠︎ low), refreshed every 15 min.
- **K1 + K2 → dictate as task**: while K1 (⌃⌘ push-to-talk) is held, K2 adds ⇧ instead of typing Return
  (works with dictation apps that use ⇧ as a modifier, e.g. "save as todo").
- Sleep timers (lights off / deep sleep) and "never sleep while charging".
- Launch at login, auto-update from GitHub Releases (checked once a day).

The remote itself works as a plain HID keyboard:
K1 = hold ⌃⌘ (push-to-talk for dictation apps), K2 = Return, K3 = Esc, knob = scroll wheel.

## Install

Download `AU05-<version>-macOS-arm64.zip` from [Releases](https://github.com/oiv-an/AU05/releases),
unzip and move `AU05.app` to `/Applications`. The app is signed with a Developer ID and notarized.

On first launch allow **Input Monitoring** and **Accessibility / post events**
(System Settings → Privacy & Security) — needed to read the remote and to post ⇧ for the K1+K2 combo.

## How battery and timers work

The dongle exposes a vendor HID channel (usage page `0xFFFC`, report `0x55`, TEA-encrypted frames).
AU05 talks to it with its own driver (`Sources/VibeKeyHID.swift`) and sends only read/write configuration
requests. It never sends Ulanzi Studio's heartbeat: that heartbeat moves all key presses from the normal
keyboard into the vendor channel, which is why buttons stop working in other apps while Studio (or its SDK)
is running.

Protocol facts (frame layout, encryption key, opcodes) were documented by
[MrCroxx/olanzi](https://github.com/MrCroxx/olanzi) — thanks!

## Build

```sh
./build.sh            # dist/AU05.app
./build.sh install    # build + install to /Applications and restart
scripts/release.sh    # signed + notarized zip for GitHub Releases
swiftc -O probes/vibekey_probe.swift -o /tmp/vibekey_probe && /tmp/vibekey_probe read   # raw channel probe
```

Requires Xcode command-line tools, macOS 13+, Apple Silicon.

## License

MIT. Ulanzi trademarks belong to their owners.
