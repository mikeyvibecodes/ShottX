# Install Shottx on a Mac

> **Quit Shottr or disable its overlapping shortcuts before launching Shottx.** A global shortcut already in use can trigger the wrong app or fail to register. You can keep both apps installed. Removing Shottr is optional.

If you downloaded the source ZIP, [build Shottx from source](../README.md#run) before following the installation steps.

## Switch from Shottr

1. In Shottr, note the global shortcuts you want to keep. Quit Shottr from its menu bar menu. Closing the editor alone can leave a menu bar utility running.
2. To keep both apps running, assign each its own global shortcuts. If Shottr returns after restarting the Mac, check its launch-at-login setting. Shottx does not change that setting.
3. Open the Shottx disk image. Read **Before Installing.txt**, then drag **Shottx.app** into Applications. Eject the image and open the installed copy. Avoid launching multiple copies at once.
4. On first launch, choose **Review Hotkeys** to inspect the bindings or **Continue** to open the capture palette. Settings → Hotkeys lets you change, clear or retry registrations. The editor's own commands apply when its window has focus.

Shottx uses ⇧⌘1 for Full Screen, ⇧⌘2 for Area and ⌃⌥⌘O for Text/QR. Other global actions are configurable. Shottx leaves macOS’s ⇧⌘3 and ⇧⌘4 unchanged. See the [shortcut guide](Shortcuts.md).

## Use Shottx from the menu bar

In **Settings → General → Startup and menu bar**, turn on **Menu bar only (never show in Dock)**. The setting takes effect immediately and persists after relaunch. Shottx keeps its menu bar icon visible and stays out of the Dock and Command-Tab switcher, even when the editor is open. Choose **Reopen Shottx** from the menu bar to return to the editor.

To start without the capture palette, also turn on **Hide the capture palette at launch**.

## Authorize only what you use

- To annotate a file, drop it on the palette. No screen capture is required.
- To capture, allow Shottx in System Settings → Privacy & Security → Screen & System Audio Recording. The exact label may vary by macOS version.
- To scroll another window automatically, grant Accessibility. Manual scrolling is available when you prefer to move the page yourself.
- Quit and reopen the installed copy if macOS requests it. Retest on a generated or nonsensitive window.
- A local build signed ad hoc can require renewed authorization after rebuilding. Use one installed copy and avoid rebuilding it during a permission-dependent test. An authorized local signature does not establish notarization.

## Check the installation

Try Area Capture on a disposable image, press Escape once to cancel, then try again. Select a small portion in the editor and copy. Paste into a blank document and check the dimensions. On the first Save, choose the destination. Reopen the saved file and inspect the edges and any redactions before sharing.

| Symptom | What to check |
|---|---|
| A shortcut opens Shottr | Quit Shottr, then choose Try Again in Shottx Settings → Hotkeys. Assign distinct keys if you want both running. |
| Shortcut conflict persists | Look for another screenshot utility or a macOS shortcut using the same combination. A different chord is reversible. |
| Screen capture works but auto-scroll fails | Verify Accessibility for the copy you launched. Keep the target in place and unobstructed. Try Manual Scrolling. |
| A previous image appears after restart | Check Settings → Advanced → History. Disk history is optional and can include original pixels behind edits. |
| A shared service is missing | Configure your own S3-compatible or HTTPS destination. No Shottr accounts, keys or paid services are transferred. |

The target is macOS 14 or later. The local disk image contains a build for the machine that produced it. For architecture, signing and reproducibility, see [Release.md](Release.md).
