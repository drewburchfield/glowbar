<h1><img src="assets/icon.png" width="36" align="absmiddle">&nbsp;GlowBar</h1>

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue)](https://support.apple.com/macos)
[![Swift](https://img.shields.io/badge/Swift-AppKit-orange)](https://developer.apple.com/swift/)

A one-click menu bar switch for the Logitech Litra Glow. No Logitech Options+ required.

If you bought a Litra Glow and just want to turn it on and off without running Logitech's software in the background, this is for you.

<p align="center"><img src="assets/menu-screenshot.png" width="340" alt="GlowBar menu with brightness and temperature sliders and presets"></p>

## The Problem

The Litra Glow is a great little light with one annoying catch: out of the box, software control means installing Logitech Options+, a heavyweight always-running app, just to click one button. The light itself speaks plain USB HID and doesn't need any of that.

## What You Get

A tiny native Swift app (one source file, zero dependencies, talks USB HID directly) that lives in your menu bar:

- **Left-click the bulb** to toggle the light on or off instantly
- **Right-click** for the controls:
  - Brightness slider
  - Color temperature slider (2700K to 6500K)
  - One-click presets: Warm, Neutral, Daylight, Cool
  - Follow Camera
  - Launch at Login
  - Check for Updates (compares against the latest GitHub release)
- The bulb icon fills in when the light is on, so you can see state at a glance
- No Dock icon, no background bloat, next to zero CPU

## Install

GlowBar talks to the light directly over USB. No CLI, no Homebrew, no drivers, nothing else to install.

### Option 1: Download a release

Grab `GlowBar.app.zip` from the [latest release](https://github.com/drewburchfield/glowbar/releases/latest), unzip, and drag GlowBar.app to /Applications. The app is ad-hoc signed (not notarized), so on first launch right-click it and choose Open, or clear quarantine with:

```bash
xattr -dr com.apple.quarantine /Applications/GlowBar.app
```

### Option 2: Build from source

You'll need the Xcode Command Line Tools (`xcode-select --install` if you don't have them). Then:

```bash
git clone https://github.com/drewburchfield/glowbar.git
cd glowbar
./build.sh
cp -R build/GlowBar.app /Applications/
open /Applications/GlowBar.app
```

That's it. Look for the bulb in your menu bar.

## Follow Camera

Right-click the bulb and enable **Follow Camera** to turn the light on when a camera starts and off when the last camera stops. GlowBar checks camera activity once a second without opening a camera feed. A video preview can switch the light on, and the light stays on while an app keeps its camera stream open.

You can still use the bulb to switch the light manually. GlowBar next changes it when camera activity changes.

## How It Works

GlowBar is a single-file AppKit app (`src/main.swift`) with a built-in IOKit HID driver for the Litra protocol: each command is a 20-byte USB HID report, and reads are a query report followed by a reply. State is polled every 15 seconds and refreshed on every interaction, so the icon stays accurate even if you change the light some other way (physical button, another tool).

Works with the Litra Glow (tested). The Litra Beam and Beam LX speak the same protocol and are detected with their correct brightness ranges, but I've only tested the Glow.

## Troubleshooting

- **The bulb icon isn't in my menu bar.** On MacBooks with a notch, macOS hides status items that don't fit when the menu bar is crowded. GlowBar is still running; free up space by removing another status item, or use an external display. The icon comes back on its own.
- **The menu says the light isn't answering.** The light is connected but not responding to commands. Unplug the Litra's USB cable, plug it back in, and hit Check Again.
- **"No Litra device found" but it's plugged in.** Try a different USB port or cable, and make sure nothing like Logitech G HUB is holding the device exclusively.

## Credits

- The HID protocol implementation is ported from [timrogers/litra-rs](https://github.com/timrogers/litra-rs) (MIT), which did the real reverse-engineering work. GlowBar is a friendly native button on top of that knowledge.

## License

MIT
