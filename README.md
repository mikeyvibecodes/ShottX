# Shottx

A free native macOS screenshot editor and menu bar app. Built in Swift with AppKit, SwiftUI, ScreenCaptureKit, Vision, Core Graphics, and Image I/O. No third-party runtime dependencies. Shottx runs independently of Shottr. [Download the latest DMG](https://github.com/mikeyvibecodes/ShottX/releases/latest/download/ShottX.dmg) for Apple silicon on macOS 14 or later, or [build from source](#run).

To keep Shottx out of the Dock even while editing, enable **Settings → General → Startup and menu bar → Menu bar only (never show in Dock)**. Use **Reopen Shottx** in the menu bar to return to the editor.

## Before installing

> **Quit Shottr or disable overlapping global shortcuts first.** Running both apps with the same bindings can launch the wrong app or prevent Shottx from registering a shortcut. You can keep Shottr installed. Many editor shortcuts match. Global defaults vary by app and configuration.

If you see a conflict, quit the competing app, then open **Shottx → Settings → Hotkeys → Try Again** or assign a different key. [Installation and privacy guide](Docs/Installation.md) · [Editor shortcuts](Docs/Shortcuts.md#editor-toolbar-quick-reference)

## Run

Build from the project root with a recent Xcode installation on macOS 14 or later. The app targets the build machine’s architecture.

```sh
Scripts/test.sh
Scripts/build.sh --dmg
Scripts/check-dmg.sh
open "$PWD/Shottx.app"
```

The build is signed ad hoc for local use. No Developer ID or notarization is included. Rebuilding can require new macOS permissions. For daily use, quit the preview, drag a single copy to Applications and launch it there.

> **Use nonsensitive images during preview testing.** Older versions through 0.2.2 have known disclosure issues with layered annotations, cropping and exports. Inspect a reopened export before sharing it. A cropped or covered label can be locked against further editing to protect the hidden text.

Open a file by dropping an image on the palette. To capture the screen, allow **Shottx** in System Settings → Privacy & Security → Screen & System Audio Recording. Accessibility lets automatic scrolling send wheel events. If macOS requests a relaunch, quit and reopen the app from the location you will use.

| Default global shortcut | Action |
|---|---|
| ⇧⌘1 | Full screen |
| ⇧⌘2 | Capture area |
| ⌃⌥⌘O | Recognize text or QR |

The remaining commands are available in the menu bar and start unassigned. Settings → Hotkeys lets you record a shortcut or right-click for a suggested combination. [Shortcut testing and compatibility](Docs/Shortcuts.md)

On first Save, choose the folder for subsequent screenshots. During area capture press Space before dragging to switch to a window, and Space again for live selection. During a drag, Space moves the selection. In the editor, drag to select, press Return to crop, A to fit the selection to content, B to pixelate, or ⌘O for text and QR. The Help window lists drawing, inspection and pin shortcuts.

## Privacy and limits

- History retains six editable captures in memory by default. Enabling disk history saves originals and editable marks, including content behind masks. Clear History removes managed history files. Independent exports and clipboard copies remain.
- Treat annotations as editable artwork. Do not use pencil strokes, text or other drawings to redact secrets. Text-only masks depend on recognition and pixelation can leave information readable. Work on nonsensitive images and inspect a reopened, flattened export before sharing.
- Escape dismisses the editor by default. Settings → Advanced offers optional whole-image Copy and Save on dismissal. Wait for clipboard completion before pasting into another app.
- Sharing requires a configured destination and confirmation. Supports S3-compatible storage and HTTPS uploads. Credentials are stored in Keychain. URL automation is opt-in.
- The editor allows up to 400,000 pixels on either axis and 90 megapixels overall. Scrolling defaults to 20,000 rows. A 2,000 px wide capture can reach 45,000 rows. Images longer than 65,000 px use PNG and may exceed the limits of other viewers.
- Open the editor’s More menu to customize toolbar order and visibility. Merge Layers can be undone. Rasterize Image (⇧⌘R) asks before permanently flattening the visible image and discarding undo history. Rasterize pasted overlays before redacting their contents.

## Develop

If you’re using a coding agent, start with the [AI contributor guide](Docs/AI/README.md). It links each kind of change to the relevant code and checks.

Omit `--dmg` for an app-only build. Ordinary launches follow the pointer. The [build and release guide](Docs/Release.md) explains isolated builds, native walkthroughs and troubleshooting. Source is under [Sources/Shottx](Sources/Shottx), with synthetic [XCTest cases](Tests/ShottxTests).

[Automation](Docs/Automation.md) · [Keyboard guide](Docs/Shortcuts.md) · [Installation](Docs/Installation.md)

### Packaged checks

Run `Scripts/verify.sh` to validate the DMG, code signature, tests, window placement, toolbar actions, editing and exported image. Use `Scripts/verify.sh --live` only with permission to capture the generated test window and scroll it. Both modes default to the built-in display. Pass `--external` before other flags to select the single external monitor, even with the laptop open. The desktop must be unlocked for visible checks. A missing grant or interrupted live test fails that run. Evidence is written to a fresh directory under `.build/verification`.

### Scope

Shottx accepts `shottx://` links and supports optional user-configured S3 and HTTPS sharing. Shottr Cloud integration is outside the scope of v2. The menu and Dock artwork is original. Some interfaces, including Backdrop and thumbnail controls, differ from Shottr. No comparative performance claim is made.

## License

Copyright © 2026 Shottx contributors. Shottx is free software distributed under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`), without warranty. The corresponding source archive includes all app code, original icon artwork and generation scripts, build scripts and tests. Use the source archive for the same version and build as the disk image.
