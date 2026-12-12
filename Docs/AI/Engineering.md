# Shottx engineering guide

Follow the action from the control the user touches to the image, file or text they receive. Check what happens if they cancel, switch documents or repeat the action before it finishes.

[Command routing](#command-routing) · [Capture](#capture) · [Editor state](#editor-state) · [Pixel privacy](#pixel-privacy) · [Output](#output) · [History and library](#history-and-library) · [Verification](#verification)

## Command routing

Decide which window owns the action before adding a handler. The same word can name two different operations. For example, global OCR starts a screen selection, while editor OCR reads the rendered image or marquee.

### App commands

- Follow [Application.route](../../Sources/Shottx/Application.swift) from the menu, palette or global hotkey. For a capture, match the ID in `Application.captures` and [Grab.Command](../../Sources/Shottx/Grab.swift). Preserve the checks for a pending Cut or an active capture.
- [Hotkeys](../../Sources/Shottx/Hotkeys.swift) owns Carbon registration. Show successful bindings through `label(_:)`. Leave the menu key equivalent empty to avoid duplicate dispatch. Check first launch, conflict and retry.
- URL access is a separate opt-in. Keep the preference check in `Application` and the allowlist in [DeepLink.parse](../../Sources/Shottx/DeepLink.swift). Reject an invalid follow-up list as a unit. Keep uploads and caller-selected file paths out of links. Pair [parser tests](../../Tests/ShottxTests/DeepLinkTests.swift) with the [automation reference](../Automation.md).

### Editor commands

Check [menu validation and dispatch](../../Sources/Shottx/Menus.swift) with a text field, a sheet and the canvas focused in turn. Text editing owns its own undo history. A background editor must stay untouched. Exercise this in [MenuShortcutTests](../../Tests/ShottxTests/MenuShortcutTests.swift).

Keep saved command IDs stable across label changes. Check [toolbar overflow](../../Sources/Shottx/Toolbar.swift), the [Help panel](../../Sources/Shottx/HelpPanel.swift) and the [shortcut guide](../Shortcuts.md) when changing a binding. Match new settings to the defaults registered in [Preferences](../../Sources/Shottx/Preferences.swift).

## Capture

### Preserve the chosen target

[Application.capture](../../Sources/Shottx/Application.swift) hides previews and remembers the visible document before [Grab.run](../../Sources/Shottx/Grab.swift) starts. On cancellation, restore the hidden editor without taking keyboard focus. A cancelled append must also preserve Repeat Area.

Keep the original window identity through a [frozen selection](../../Sources/Shottx/Selector.swift). If the selected window or the overlapping stack above it changed during the freeze, ask the user to select again. For Add Capture, check `canAppend` against the original document and its `editRevision`. A newer thumbnail can change the current history entry while the picker is open.

### Check coordinates at the boundary

[CaptureEngine.display](../../Sources/Shottx/CaptureEngine.swift) converts global AppKit points into display-local, top-left coordinates. Clip to each display, round outward in backing pixels, then convert the source rectangle back to points. In `Grab.composite`, only intersecting displays determine scale. Test a selection crossing staggered 1× and 2× displays and assert that gaps stay transparent in [GrabTests](../../Tests/ShottxTests/GrabTests.swift).

### Stop scrolling safely

[Scrolling.Source](../../Sources/Shottx/Scrolling.swift) checks the target before wheel input and on both sides of a frame grab. Keep checks adjacent to those operations. Manual scrolling must work without posting events. An interruption can preserve verified rows, while cancellation discards the capture.

Use the injected callbacks in [StitchTests](../../Tests/ShottxTests/StitchTests.swift) to change the window or revoke access during a wait. Assert that no further wheel input reaches the changed target.

Keep the stitcher’s height limit consistent with [Raster.fits](../../Sources/Shottx/Raster.swift). A wider selection can reach the pixel budget first. Check the full save and reload path for unusually tall captures in [LongPNGTests](../../Tests/ShottxTests/LongPNGTests.swift).

## Editor state

### Make one gesture one undo step

1. Keep a drag or slider preview in [Canvas](../../Sources/Shottx/Canvas.swift) or [StrokeControls](../../Sources/Shottx/StrokeControls.swift). The document still contains the last committed pixels.
2. On release, check the original page and revision. Use `Canvas.addMark` for a new mark and `Canvas.edit` to update a selected mark in place. Both pass the previous page to [Document.commit](../../Sources/Shottx/Document.swift), which manages undo, asset retention and change notifications.
3. On Escape, discard the preview. Test a late mouse-up after cancellation and verify that Redo still works. See [StrokeControlsTests](../../Tests/ShottxTests/StrokeControlsTests.swift).

### Keep input and output consistent

Route image output through [Editor.prepareForOutput](../../Sources/Shottx/EditorCommands.swift). It blocks pending cuts and active gestures before committing [inline text](../../Sources/Shottx/InlineText.swift). Test both the blocked command and the result after release in [GestureOutputTests](../../Tests/ShottxTests/GestureOutputTests.swift).

For sheets or background effects, capture the document instance and `revision` before starting work. Check both before applying the result. Two documents can have the same revision. Completing a pending cover advances `revision` while leaving `editRevision` unchanged.

For a new [tool](../../Sources/Shottx/Model.swift), check drawing in [Ink](../../Sources/Shottx/Ink.swift), hit testing and handles in Canvas, [shortcuts](#command-routing), [crop behavior](#pixel-privacy) and [history decoding](#history-and-library).

## Pixel privacy

Use a synthetic image with a distinct color just outside the crop or beneath an opaque cover. Verify that the hidden color stays absent from the rendered result, the copied image and a reopened export. An editor preview alone can miss a disclosure.

### Crops and layers

- Use [Document.rendered](../../Sources/Shottx/Document.swift) for the visible composite. The base image can contain cropped and covered pixels. Keep `baseMask`, `visibleMask` and `maskFrame` consistent through rotation, resizing and canvas expansion.
- Clip source pixels before interpolation, as [Ink.drawOverlay](../../Sources/Shottx/Ink.swift) does. A destination clip can still blend hidden neighbors into the edge. A lens samples the visible layers at native resolution, excluding other lenses.
- Preserve [caption and extraction checks](../../Sources/Shottx/Clipboard.swift) when adding ways to edit, duplicate or raise marks. Paste a clipped label into a second document and uncrop it there. Hidden text must stay inaccessible.

### Redaction

[Editor.redact](../../Sources/Shottx/EditorCommands.swift) rejects overlapping artwork that needs rasterizing. Keep the solid cover in place while Vision runs and on failure. Resolve the result through [Editor.resolveRedaction](../../Sources/Shottx/Editor.swift) so it follows its original document and asset through undo and redo.

Test transparency in both patch types. A transparent pixel in a full replacement erases the original. In an isolated text patch it leaves the original visible. Keep Merge undoable and Rasterize explicitly confirmed. Avoid promises of secure erasure. See the [privacy limits](../../README.md#privacy-and-limits).

Start with [CropPrivacyTests](../../Tests/ShottxTests/CropPrivacyTests.swift), [OverlayPrivacyTests](../../Tests/ShottxTests/OverlayPrivacyTests.swift) or [InteractionPrivacyTests](../../Tests/ShottxTests/InteractionPrivacyTests.swift).

## Output

Trace the caller into [Output.perform](../../Sources/Shottx/Output.swift). For multiple capture actions, [Application.deliver](../../Sources/Shottx/Application.swift) renders once before suspending. Keep each destination on that snapshot even if the editor changes during a save.

### Copy, Cut and drag

Toolbar Copy renders the image or marquee. Edit → Copy can transfer an editable mark. Test both paths in [ClipboardStateTests](../../Tests/ShottxTests/ClipboardStateTests.swift).

Reserve a [ClipboardWrite](../../Sources/Shottx/Transfer.swift) before asynchronous work and claim it only when data is ready. A later copy must win. For [marquee Cut](../../Sources/Shottx/Clipboard.swift), publish first, then recheck the document, revision and selection before removing pixels. Test a failed encode and a moved marquee.

For a pin or thumbnail, use `Output.performFloatingAction` to protect the editor open at click time. Enable Copy on Escape, copy a small pinned selection, then dismiss the larger editor. Check that the selection survives both immediate dismissal and dismissal after the copy completes. See [OCRDismissalTests](../../Tests/ShottxTests/OCRDismissalTests.swift).

### Save and quit

[Export](../../Sources/Shottx/Export.swift) creates new files exclusively. Save As and comparison GIF use `Export.Selection` to recheck an approved replacement before writing. Test a collision and a file changed during encoding in [ExportTests](../../Tests/ShottxTests/ExportTests.swift).

Register saves with [PendingExports](../../Sources/Shottx/PendingExports.swift) before starting the task. Release them on success, error and cancellation. Test [immediate quit](../../Tests/ShottxTests/PendingExportsTests.swift) and quitting during an accepted [drag file promise](../../Tests/ShottxTests/FilePromiseTests.swift). The drag’s public PNG and promised file should use the same snapshot.

### Upload

Keep confirmation tied to the approved [upload profile](../../Sources/Shottx/Sharing.swift). Recheck it after credential lookup and before sending. Keep credentials in Keychain and redirects disabled. Inject credentials and transport as in [SharingTests](../../Tests/ShottxTests/SharingTests.swift) to prove that a destination change prevents sending any bytes.

## History and library

History can retain the original capture and editable marks, including pixels behind a mask. The library browses independent files in the save folder. Clearing history must leave those files alone.

### Change editable history

- When changing [Page or Mark](../../Sources/Shottx/Model.swift), test decoding an older page with the new field absent. Review `validForHistory`, `Page.keys` and `historyAssets` together. A referenced image must survive undo and a trip through disk history.
- Keep [HistoryStore](../../Sources/Shottx/HistoryStore.swift) operations on its serial queue. Write assets before publishing the index and prune only after success. Preserve directory-relative operations and symlink checks. A malformed entry can be skipped. An I/O error reading the index must stop the save before it can evict valid images.
- Test a pending edit followed by clearing history or lowering the limit. [Application](../../Sources/Shottx/Application.swift) can still own an open document after eviction. A late callback must never restore a removed entry. Use an isolated directory as in [HistoryStoreTests](../../Tests/ShottxTests/HistoryStoreTests.swift).

### Change library search

Treat a [LibraryFile](../../Sources/Shottx/Library.swift) as a specific file version. Recheck it after OCR and before opening or trashing. Only Open may default to the first result. Close the model to cancel scanning and indexing.

Use [LibraryStateTests](../../Tests/ShottxTests/LibraryStateTests.swift) to replace a file during recognition, keeping its name, size and modification time. Check that stale text, thumbnails and selection cannot transfer to the replacement.

## Verification

### Start with XCTest

Use macOS 14 or later with full Xcode. From the repository root, run a focused suite while iterating, then the full suite for code changes.

```sh
Scripts/test.sh --filter CropPrivacyTests
Scripts/test.sh
```

[The wrapper](../../Scripts/test.sh) forwards Swift test arguments and uses `SHOTTX_TEST_DIR` for its scratch directory. Check the XCTest counts, failures and skips. A trailing Swift Testing summary can show zero tests.

For a new test, generate pixels with [Raster.render](../../Sources/Shottx/Raster.swift). Use [private pasteboards](../../Tests/ShottxTests/ClipboardStateTests.swift), [temporary history and defaults](../../Tests/ShottxTests/ApplicationRoutingTests.swift) and injected callbacks. Trigger a conflicting edit inside the callback and await completion to reproduce races reliably.

### Choose the additional check

| Question | Check |
| --- | --- |
| Does the layout work in light and dark appearances? | `Scripts/review-native.sh windows` links the testable module. Inspect both sets of snapshots under `.build/verification`. |
| Does the editor respond during a gesture? | Run `Scripts/review-native.sh experience` for a rectangle drag that changes direction and a delayed Save that completes during typing. For thickness and opacity, `Scripts/verify.sh` checks [live slider previews and a single undo](../../Sources/Shottx/Diagnostics/SliderInteractionCheck.swift). |
| Can a user cancel Save As safely? | `Scripts/review-native.sh save` cancels the panels and checks writers separately. Successful panel confirmation is a separate manual check. |
| Did a rendering change affect performance? | Compare median and p95 for the same [benchmark](../../Sources/Shottx/Diagnostics/Benchmark.swift) workload with `--benchmark`. It excludes capture, window presentation and disk I/O. |
| Does the packaged build work? | Follow the [isolated build steps](../Release.md) before `Scripts/verify.sh`. Distinguish packaged diagnostics from the linked walkthroughs in the [verification script](../../Scripts/verify.sh). |

Run [native reviews](../../Scripts/review-native.sh) one at a time on an unlocked desktop. Get consent before live capture or input posting. Keep the designated test window visible. Treat missing permissions, lost focus or skipped stages as gaps in the [review](Contributing.md). See [installation and permissions](../Installation.md) for troubleshooting.
