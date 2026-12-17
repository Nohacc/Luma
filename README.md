# Luma

A lightweight, native macOS Dynamic Island app built in **Swift 6** (SwiftUI + AppKit + CoreAnimation `CADisplayLink` + macOS 26 `NSGlassEffectView` Liquid Glass).

## Features
- **Seamless 120fps Notch Integration:** Pitch-black `#000000` when collapsed with spinning circular vinyl album art, live circular progress ring, and animated equalizer — morphing smoothly via VSync `CADisplayLink` damped spring physics into crystal-clear Liquid Glass when hovered, and auto-hiding in fullscreen apps/videos.
- **Non-Focus-Stealing:** Hovering or clicking inside Luma never steals keyboard focus from your active apps (only enables keyboard focus when explicitly clicking the Clipboard search bar).
- **Music Hub & 120fps Native Synced Lyrics:** Supports **Spotify**, **Apple Music**, and **YouTube** (Safari & Chrome) with native 120fps `CADisplayLink` sub-pixel progress scrubber, continuous-phase equalizer, album art ambient glow rim, and Spotify-style CoreText/CALayer synced lyrics via LRCLIB (click any line to seek, trackpad scroll to peek).
- **3-Mode StandBy Lock Screen (`Gọn` · `Lời bài hát` · `Bìa nhạc`):** Syncs with macOS's native Aerial Lock Screen video/wallpaper, centered crystal-clear Liquid Glass music player, full synced lyrics column, full album art showcase, keyboard shortcuts (`Esc` unlock, `Space` play/pause, `←`/`→` track, `1`/`2`/`3` mode), and one-click Display Sleep.
- **Notch System HUDs & Clipboard History (`Nhớ tạm`):** Sleek Volume & Brightness HUDs and Copy toast dropping directly under the notch, plus a searchable clipboard history tab (automatically ignores password manager concealed entries).
- **Quick Front Camera Mirror:** One-click mirrored front camera preview right inside the island that turns off and releases the camera hardware the instant you close or switch tabs.
- **Timetable (`TKB`) & Exam Countdown (`Lịch thi`):** Import `.ics` schedules with semester separation, school-week navigation, holiday (`EXDATE`) support, file manager, and 4-stage exam reminders (`7d`, `3d`, `1d`, `2h`).
- **Floating Drop Box & Shelf (`Tệp`) with Native Quick Look:** Smart file-drag detection near your cursor (zero false triggers in games/text selection), file size & PDF page count / folder item badges, drag-and-drop in/out, AirDrop sharing, and `Space` Quick Look preview with automatic Drop Box dodging.

## Download & Install (Ready-to-Use DMG)
1. Download the latest installer: **[Luma.dmg](https://github.com/Nohacc/Luma/releases/latest/download/Luma.dmg)**
2. Open `Luma.dmg` and drag **Luma** into **Applications**.
3. Launch **Luma** from Applications (or Spotlight).

> **First launch note (macOS Gatekeeper):** Because Luma is an open-source app signed ad-hoc without a paid Apple Developer ID notarization certificate, macOS may block the first launch after downloading from the internet. To allow it in 1 second, run:
> ```bash
> xattr -cr /Applications/Luma.app && open /Applications/Luma.app
> ```
> *(Or right-click `Luma.app` → **Open**, or go to **System Settings → Privacy & Security → Open Anyway**.)*

## Requirements
- Apple Silicon Mac (`arm64`)
- macOS 14.0+ (macOS 26 Tahoe recommended for native `NSGlassEffectView` Liquid Glass; falls back to `NSVisualEffectView` on macOS 14–15)
- Swift 6 / Xcode Command Line Tools *(only required if building from source)*

## Build from Source & Package DMG
```bash
chmod +x scripts/build_app.sh scripts/create_dmg.sh
./scripts/build_app.sh
open build/Luma.app

# Package distributable Luma.dmg
./scripts/create_dmg.sh
```
