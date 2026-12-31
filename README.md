# Replay

A hyper-performant macOS menu-bar app that keeps a rolling screen-only replay buffer for instant bug reports. Hit a hotkey, trim the last two minutes with a filmstrip scrubber, jot a quick note, and export a self-contained folder — no account, no cloud upload, and no microphone or system audio capture.

<p align="center">
  <img src="docs/media/hud.png" alt="Replay floating save HUD with filmstrip trimmer and notes" width="540" />
</p>

## Demo

Hit **⌃⌥⌘R** anywhere, drag the trim handles, add a note, and press **⌘↩** to export `clip.mp4`, `notes.md`, and `meta.json` straight to `~/Replays`:

<p align="center">
  <img src="docs/media/demo.gif" alt="Replay end-to-end demo: hotkey, filmstrip trim, notes, and Finder export" width="760" />
</p>

## Features

- **Always-on, low overhead:** Hardware H.264 via ScreenCaptureKit + VideoToolbox (~0.02% CPU idle, ~1.3% CPU active, ~12 MB RSS). Unchanged frames are skipped; no raw frames are retained.
- **Screen-only by design:** Never requests microphone access or captures audio, so it never interferes with voice recorders or calls.
- **Instant trim, split & stitch HUD:** **⌃⌥⌘R** freezes the rolling buffer into a resizable dark-glass floating editor with a multi-clip filmstrip timeline. Trim handles adjust any clip, **⌘B** splits at the playhead, **⌘⌫** cuts out a middle section (or click a cut section to restore it), and playback + **⌘↩** export instantly stitch the kept clips with zero re-encoding. **Esc** discards; background recording continues uninterrupted.
- **Clean folder output:** Each save creates a dated folder in `~/Replays` containing `clip.mp4`, `notes.md`, and `meta.json` (source app, display, duration, timestamp), reveals it in Finder, and copies its path to the clipboard.
- **No Accessibility permission:** Global shortcut uses Carbon `RegisterEventHotKey`, so Screen Recording is the only permission required.

## Settings

Configure the captured display (default: display under cursor), resolution cap (`720p`, `1080p`, or `4K` without upscaling), frame rate, buffer length (`1–10 min`), shortcut, output folder, and launch at login:

<p align="center">
  <img src="docs/media/settings.png" alt="Replay Settings window" width="495" />
</p>

## Build and run

Requires macOS 14 or newer, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The generated `.xcodeproj` is not checked in.

```sh
xcodegen generate
xcodebuild -scheme Replay -configuration Release -derivedDataPath .build/release build
open .build/release/Build/Products/Release/Replay.app
xcodebuild -scheme Replay -derivedDataPath .build test
```

Select **Start Recording** in the menu bar if macOS blocks the initial capture. Allow the app in **System Settings → Privacy & Security → Screen & System Audio Recording**, and reopen it if requested. (The macOS permission label mentions audio, but Replay only registers a screen video output.)

## Pipeline

ScreenCaptureKit delivers screen frames as NV12 surfaces directly into VideoToolbox's hardware H.264 encoder with no application-level raw frame buffer; idle screen updates are skipped. `AVAssetWriter` remuxes compressed samples into independent, keyframe-started MP4 segments (~2 seconds each during motion). Old segments are deleted as the time window advances; freezing a replay pins its segments while the HUD is open. Leftover cache files from prior runs are cleaned on launch.

`AVMutableComposition` stitches the retained ranges, and `AVAssetExportSession` exports with passthrough (no re-encode, snapping trims to keyframe boundaries). Launch at login uses `ServiceManagement` (`SMAppService`).
