# Background Sounds Toggle

A one-click menu bar switch for macOS **Background Sounds**, the Accessibility feature that plays rain, ocean, noise and other ambient sounds (System Settings › Accessibility › Audio › Background Sounds).

## Download

Download **Background-Sounds-Toggle.zip** from the [latest release](../../releases/latest), unzip it, and move **Background Sounds Toggle** to your Applications folder.

The app is signed and notarized by Apple, so it opens without security warnings. It needs macOS 13 Ventura or later and runs on Apple silicon and Intel Macs.

## Use

- **Click** the wave icon in the menu bar to turn Background Sounds on or off. When it's off, the icon dims and shows a slash.
- **Right-click** (or Control-click) for more:
  - choose a sound (choosing one also turns Background Sounds on). The menu lists the sounds you've downloaded; **Download More Sounds in Settings…** opens System Settings, where picking a sound downloads it.
  - set the volume
  - **Open at Login**
  - open Accessibility settings, or quit
- With **VoiceOver or the keyboard**, pressing the icon opens the menu; its first item turns Background Sounds on or off.
- The icon stays in sync when Background Sounds is changed from Control Center or System Settings.

## How it works

macOS has no public API for Background Sounds. The app uses the same internal settings object that Control Center uses (`HUComfortSoundsSettings` in Apple's private HearingUtilities framework), so changes take effect immediately.

Because that interface is undocumented, a future macOS update could break the app. The app checks each part before using it: if the on/off switch is missing, the menu bar icon turns into a warning triangle; if only the sound or volume controls are missing, those menu items are hidden. Tested on macOS 27.2 on Apple silicon.

Sounds chosen in the app point at the full-length recordings macOS downloads (about 30 minutes each). macOS also includes a short preview clip of every sound; the app never selects those, because they loop audibly. If macOS later updates a sound's recordings and it stops playing, choose it again.

## Build from source

The whole app is [`main.swift`](main.swift).

- `./build.sh --install` builds a copy for your own Mac, installs it in `~/Applications` and launches it. Apple's Command Line Tools are enough (`xcode-select --install`).
- `./build.sh --release` archives with Xcode, signs with a Developer ID, notarizes with Apple, and writes `Background-Sounds-Toggle.zip`, keeping the archive (with debug symbols for reading crash reports) in `build/`. It needs Xcode signed in to the team set as `DEVELOPMENT_TEAM` in `BackgroundSoundsToggle.xcodeproj`.
