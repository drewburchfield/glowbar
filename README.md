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

A tiny native Swift app (one source file, no dependencies) that lives in your menu bar:

- **Left-click the bulb** to toggle the light on or off instantly
- **Right-click** for the controls:
  - Brightness slider
  - Color temperature slider (2700K to 6500K)
  - One-click presets: Warm, Neutral, Daylight, Cool
  - Launch at Login
  - Check for Updates (compares against the latest GitHub release)
- The bulb icon fills in when the light is on, so you can see state at a glance
- No Dock icon, no background bloat, next to zero CPU

## Install

GlowBar drives the light through the excellent [litra](https://github.com/timrogers/litra-rs) CLI, so install that first:

```bash
brew install litra
```

You'll also need the Xcode Command Line Tools to build (`xcode-select --install` if you don't have them). Works on Apple Silicon and Intel; GlowBar finds the litra CLI in either Homebrew location.

### Option 1: Download a release

Grab `GlowBar.app.zip` from the [latest release](https://github.com/drewburchfield/glowbar/releases/latest), unzip, and drag GlowBar.app to /Applications. The app is ad-hoc signed (not notarized), so on first launch right-click it and choose Open, or clear quarantine with:

```bash
xattr -dr com.apple.quarantine /Applications/GlowBar.app
```

### Option 2: Build from source

```bash
git clone https://github.com/drewburchfield/glowbar.git
cd glowbar
./build.sh
cp -R build/GlowBar.app /Applications/
open /Applications/GlowBar.app
```

That's it. Look for the bulb in your menu bar.

## How It Works

GlowBar is a single-file AppKit app (`src/main.swift`) that shells out to the `litra` CLI, which talks to the light directly over USB HID. State is polled every 15 seconds and refreshed on every interaction, so the icon stays accurate even if you change the light some other way (physical button, Raycast, another tool).

Works with the Litra Glow. The Litra Beam and Beam LX use the same CLI, so they will likely work too, but I've only tested the Glow.

## Credits

- [timrogers/litra-rs](https://github.com/timrogers/litra-rs) does the actual USB heavy lifting. GlowBar is just a friendly button on top of it.

## License

MIT
