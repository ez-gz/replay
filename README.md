# Replay

A macOS menu-bar app that keeps a rolling screen-only replay for quick bug reports. No account, network upload, system audio, or microphone capture.

## Build and run

Requires macOS 14 or newer, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The generated project is not checked in.

```sh
xcodegen generate
xcodebuild -scheme Replay -configuration Release -derivedDataPath .build/release build
open .build/release/Build/Products/Release/Replay.app
xcodebuild -scheme Replay -derivedDataPath .build test
```

Select **Start Recording** in the menu bar if macOS blocks the initial capture. Allow the app in **System Settings → Privacy & Security → Screen & System Audio Recording**, and reopen it if requested. The permission label mentions audio; the app only registers a screen video output. The global shortcut does not require Accessibility or Input Monitoring. Local builds use ad-hoc signing; after a rebuild macOS may ask for approval again.

## Use

- **⌃⌥⌘R** opens the recent video; play or scrub it, adjust the start/end sliders, and type any notes. **⌘↩** saves and **Esc** discards. The preview does not stop background recording.
- A save reveals a dated folder in Finder and copies its path. The folder contains `clip.mp4`, `notes.md` and `meta.json`. Nothing is uploaded. Protected content is subject to macOS capture restrictions.
- Settings change the display, resolution (up to 720p, 1080p or 4K without upscaling), frame-rate cap, buffer length, shortcut, output location, and launch at login. By default the capture starts on the display under the cursor, at up to 1080p and 30 fps, retaining two minutes. **Pause Recording** clears the rolling buffer; capture settings changes also start a fresh buffer. Previously exported files are unaffected.

## Pipeline

ScreenCaptureKit delivers screen frames as NV12 surfaces. VideoToolbox uses a hardware H.264 encoder, with no application-level raw frame buffer; idle screen updates are skipped. One short run of compressed samples is held in memory. AVAssetWriter remuxes those samples into independent, keyframe-started MP4 files, usually about two seconds long during movement. A still screen is represented by a longer sample rather than repeatedly encoding the same pixels. Old files are released as the time window advances; a frozen replay pins its files while the editor is open. On launch leftover cache files from prior runs are removed.

AVMutableComposition combines the retained ranges. Export uses AVFoundation passthrough, so trims can snap to video sample/keyframe boundaries. The output directory defaults to `~/Replays`. Login at launch uses ServiceManagement; macOS may require approval in Login Items.
