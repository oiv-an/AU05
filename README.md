# AU05 — menu-bar companion for Ulanzi Vibe Key AU05

A tiny native macOS menu-bar app that replaces Ulanzi Studio for the **Ulanzi Vibe Key AU05** remote
(USB dongle `0xFFF1:0x00DD`).

- Shows which control was pressed right in the menu bar (`K1 🎙`, `K2 ✓`, `K3 ✕`, `Knob ↻/↺`).
- Menu-bar icon of the remote with battery percent next to it (⚡ charging, ⚠︎ low).
- Indicator light set to minimal brightness on first run.
- Indicator light menu: steady / breathing, brightness, breathing speed, per LED slot.
- Optional: LEDs breathe while K1 (push-to-talk) is held.
- Launch at login, auto-update from GitHub Releases (checked once a day).

The remote itself works as a plain HID keyboard without any software:
K1 = hold ⌃⌘ (push-to-talk for dictation apps), K2 = Return, K3 = Esc, knob = scroll wheel.

## Install

Download `AU05-<version>-macOS-arm64.zip` from [Releases](https://github.com/oiv-an/AU05/releases),
unzip and move `AU05.app` to `/Applications`. The app is signed with a Developer ID and notarized.

On first launch allow **Input Monitoring** (System Settings → Privacy & Security) — it is needed to read
the remote's buttons.

## Battery and light: vendor SDK

Battery and indicator-light commands are encrypted by the device firmware, so AU05 uses Ulanzi's own SDK
(`Ulanzi_Studio.dylib`). It is proprietary and **not included** in this repository or the release.
On first start the app copies it from an installed Ulanzi Studio
(`/Applications/Ulanzi Studio.app`) to `~/Library/Application Support/AU05/`. After that Ulanzi Studio can be
quit or removed. Without the SDK the app still shows button presses; battery and light are disabled.

## Build

```sh
./build.sh            # dist/AU05.app
./build.sh install    # build + install to /Applications and restart
scripts/release.sh    # signed + notarized zip for GitHub Releases
```

Requires Xcode command-line tools, macOS 13+, Apple Silicon.

## License

MIT for the code in this repository. Ulanzi trademarks and the Ulanzi SDK belong to their owners.
