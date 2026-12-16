# Luma

A lightweight, native macOS Dynamic Island app built in **Swift 6** (SwiftUI + AppKit + macOS 26 `NSGlassEffectView` Liquid Glass).

## Features
- **Seamless Notch Integration:** Pitch-black `#000000` when collapsed to blend into the MacBook notch (or compact floating pill on non-notched Macs / external displays), morphing smoothly via VSync `CADisplayLink` damped spring physics into translucent Liquid Glass when hovered.
- **Non-Focus-Stealing:** Hovering or interacting with Luma never steals keyboard focus from your active apps.
- **Music Hub:** Supports **Spotify** and **YouTube** (Safari & Chrome) with live progress scrubber, album art accent glow, and 6-bar equalizer.
- **Timetable (`TKB`) & Exam Countdown (`Exams`):** Import `.ics` schedules with semester separation, school-week navigation, holiday (`EXDATE`) support, and 4-stage exam reminders (`7d`, `3d`, `1d`, `2h`).
- **Floating Drop Box & Shelf:** Hold-to-appear floating Drop Box near your cursor when dragging files, drag-and-drop in/out, and AirDrop sharing.

## Requirements
- Apple Silicon Mac (`arm64`)
- macOS 14.0+ (macOS 26 Tahoe recommended for native `NSGlassEffectView` Liquid Glass; falls back to `NSVisualEffectView` on macOS 14–15)
- Swift 6 / Xcode Command Line Tools

## Build & Run
```bash
chmod +x scripts/build_app.sh
./scripts/build_app.sh
open build/Luma.app
```
