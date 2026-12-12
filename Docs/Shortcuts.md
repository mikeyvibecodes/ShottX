# Shottx keyboard shortcuts

## Global actions

Only the three entries in the middle column start enabled. Open Settings → Hotkeys to record a different key, or right-click an unassigned row for its suggested shortcut. Use Try Again after quitting an app that held the same shortcut. Shottx leaves the macOS screenshot shortcuts unchanged.

| Action | Enabled initially | Suggested in Settings |
|---|---|---|
| Full screen | ⇧⌘1 | |
| Area | ⇧⌘2 | |
| Text and QR | ⌃⌥⌘O | |
| Window / active window | | ⌃⌥⌘5 / ⌃⌥⌘6 |
| Repeat / delay | | ⌃⌥⌘R / ⌃⌥⌘D |
| Scroll down / up / manually | | ⌃⌥⌘S / ⌃⌥⌘U / ⌃⌥⌘M |
| Open last / clipboard | | ⌃⌥⌘E / ⌃⌥⌘V |
| Append / library | | ⌃⌥⌘A / ⌃⌥⌘L |

## Editor toolbar quick reference

These keys work when the canvas has focus. While typing, finish or cancel the text edit first. The letter shortcuts also work for tools hidden under More.

| Action | Key | Action | Key |
|---|---|---|---|
| Select | V | Arrow | A |
| Text | T | Ruler | U |
| Rectangle | R | Oval | O |
| Line | L | Pen | D |
| Blur or erase | B | Magnify | M |
| Highlight | H | Spotlight | S |
| Counter | C | Backdrop | K |
| Copy | ⌘C | Copy entire image | ⇧⌘C |
| Save | ⌘S | Save As | ⇧⌘S |
| Pin | ⌘P | Upload | ⌘E or F2 |
| Recognize text or QR | X or ⌘O | Paste | ⌘V |
| Switch points and pixels | P | Zoom to fit | ⌘1 |

The toolbar Copy button copies the screenshot with its annotations. A rectangular selection limits the result to that area. To copy only the selected arrow, label or other editable mark, press ⌘C. Use ⇧⌘C to copy the entire image at any time.

With a marquee active, A adjusts the region, B pixelates it and C copies its average color. Escape clears the selection. A second press dismisses the editor. In Settings → Advanced you can opt into copying the whole screenshot on idle Escape. Explicit copies, cuts, color samples, OCR and uploads take precedence until the next edit. Hold 1 or 2 over the canvas to preview a measurement. Tab copies a sampled color on the canvas and inserts the sampled color during inline typing. Return commits text, Shift-Return inserts a new line and Escape cancels the draft. Use Settings → Hotkeys to assign a global key to Add Capture.

## Diagnostic modes

Run only one Shottx instance at a time for registration tests. Closing the editor leaves the menu bar app running. Quit from the menu after saving your work.

- `--hotkey-test` registers the default and suggested physical keys for the duration of a fresh diagnostic process. It uses application-targeted Carbon events. It does not overwrite saved overrides.
- `--built-in --live-hotkey-test` requires event-posting access. It presents a dedicated built-in-display window and checks each successfully registered combination through Quartz key events. The callback records IDs. It never routes commands to live screenshots, files or uploads.
- `--built-in --ui-test` drives an editor, palette, pins, thumbnail and settings with generated content. Its non-destructive output callbacks are local. The button and keyboard tests have separate entry points.
- `--built-in --selection-test` drives the frozen selector with a generated display-sized grid. The live desktop capture check uses a separate generated window.

Retain the hash of the exact binary alongside results. A successful registration test is not evidence of a physical keystroke or an end-to-end capture through that key. A keyboard layout, a remapping utility or another shortcut owner can change behavior on a different Mac.

