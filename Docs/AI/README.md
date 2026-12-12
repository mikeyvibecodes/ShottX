# Shottx AI contributor guide

Use [Contributing](Contributing.md) to plan a change and prepare it for review. Jump to the relevant section of the [engineering guide](Engineering.md) for implementation details and tests.

| If the change affects… | Read |
| --- | --- |
| Menus, key bindings, settings or URL commands | [Command routing](Engineering.md#command-routing) |
| Screen selection, multiple displays or scrolling | [Capture](Engineering.md#capture) |
| Drawing tools, gestures, text or undo | [Editor state](Engineering.md#editor-state) |
| Cropping, masks, lenses or redaction | [Pixel privacy](Engineering.md#pixel-privacy) |
| Copy, Cut, drag, save or upload | [Output](Engineering.md#output) |
| Editable history, saved files or library search | [History and library](Engineering.md#history-and-library) |
| Test selection, native walkthroughs or packaged builds | [Verification](Engineering.md#verification) |

## Working in this package

- Run commands from the root containing [Package.swift](../../Package.swift). The Swift 5.10 manifest targets macOS 14 and defines the `Shottx` executable and `ShottxTests`. Follow the [formatter settings](../../.swift-format) and keep changes local to the affected code.
- Keep AppKit event handling on `@MainActor`. Pass snapshots to background work. After an `await`, check whether the same document, selection or destination still owns the result.
- Use generated images and isolated test storage. Keep personal captures, private OCR text and credentials out of commits and reports. Share only the synthetic evidence needed for review.
- Report what changed, which checks ran, and anything still unverified. Update the relevant user guide when a command or workflow changes.
