import AppKit

@MainActor
enum SliderInteractionCheck {

    static func run(_ editor: Editor) throws {
        let window = editor.window, canvas = editor.canvas
        func failure(_ detail: String) -> NSError {
            NSError(
                domain: "Editor controls", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Stroke slider failed: " + detail])
        }
        guard window.isVisible, window.isKeyWindow, window.attachedSheet == nil,
            window.firstResponder === canvas, let root = window.contentView, let frame = root.superview,
            !DisplayPlacement.constrained || DisplayPlacement.isOnRequestedScreen(window),
            NSEvent.pressedMouseButtons == 0, editor.strokeTracking == nil
        else { throw failure("expected an idle, focused editor") }

        let original = editor.doc, weight = canvas.weight, opacity = canvas.opacity
        let doc = Document(original.base)
        editor.doc = doc
        defer {
            editor.doc = original
            canvas.weight = weight
            canvas.opacity = opacity
            editor.reset()
        }
        editor.reset()
        let mark = Mark(tool: .rect, a: CGPoint(x: 64, y: 52), b: CGPoint(x: 192, y: 132), weight: 3)
        canvas.addMark(mark)

        func check(_ slider: StrokeSlider) throws {
            let isWidth = slider === editor.weight
            let name = isWidth ? "width" : "opacity"
            let revision = doc.revision
            root.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard slider.window === window, slider.isEnabled, !slider.isHiddenOrHasHiddenAncestor,
                slider.isContinuous, slider.target === editor, slider.action == #selector(Editor.changed(_:)),
                let cell = slider.cell as? NSSliderCell
            else { throw failure("expected a visible continuous \(name) control wired to the editor") }
            let start = cell.knobRect(flipped: slider.isFlipped).middle
            guard slider.bounds.contains(start), root.hitTest(frame.convert(start, from: slider)) === slider else {
                throw failure("cannot hit the \(name) knob")
            }

            // Width starts low and opacity high. Cross the midpoint, then reverse back to it.
            let travel = slider.bounds.midX - start.x
            let offsets: [CGFloat] = [0, 0.5, 1.5, 1, 1]
            let time = ProcessInfo.processInfo.systemUptime - 4.0 / 60
            let gesture = Int.random(in: 1...Int(Int16.max))
            func event(_ type: NSEvent.EventType, _ step: Int) throws -> NSEvent {
                let point = start.shifted(travel * offsets[step], 0)
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: slider.convert(point, to: nil), modifierFlags: [],
                        timestamp: time + Double(step) / 60, windowNumber: window.windowNumber,
                        context: nil, eventNumber: gesture, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                else { throw failure("create \(name) \(type)") }
                return event
            }
            func matches(_ candidate: Mark?, _ expected: Mark) -> Bool {
                candidate?.weight == expected.weight && candidate?.opacity == expected.opacity
            }
            let down = try event(.leftMouseDown, 0), up = try event(.leftMouseUp, 4)
            let drags = try (1...3).map { try event(.leftMouseDragged, $0) }
            var expected = mark
            do {
                window.sendEvent(down)
                defer { window.sendEvent(up) }
                for (index, drag) in drags.enumerated() {
                    window.sendEvent(drag)
                    let previous = isWidth ? expected.weight : expected.opacity
                    let value: CGFloat = isWidth ? slider.doubleValue : slider.doubleValue / 100
                    let increasing = index < 2 ? isWidth : !isWidth
                    if isWidth { expected.weight = value } else { expected.opacity = value }
                    guard (increasing ? value > previous : value < previous),
                        let preview = editor.strokePreview, preview.index == 0, matches(preview.mark, expected),
                        doc.revision == revision, matches(doc.page.marks.first, mark)
                    else { throw failure("incorrect live \(name) preview at drag step \(index + 1)") }
                    canvas.displayIfNeeded()
                }
            }
            guard editor.strokePreview == nil, editor.strokeTracking == nil, doc.revision == revision + 1,
                doc.page.marks.count == 1, matches(doc.page.marks.first, expected)
            else { throw failure("\(name) release did not commit the last preview exactly once") }
            editor.run("undo")
            guard doc.page.marks.count == 1, matches(doc.page.marks.first, mark) else {
                throw failure("one undo did not restore the original \(name)")
            }
        }

        try check(editor.weight)
        // Undo clears the selection. Restore it before expanding and measuring the inspector.
        canvas.selected = 0
        canvas.refresh()
        let expand = editor.alpha.isHidden
        guard
            let toggle = editor.footer.subviews.first(where: { $0.identifier?.rawValue == "toggleOpacity" })
                as? NSButton, toggle.isEnabled, !toggle.isHiddenOrHasHiddenAncestor
        else { throw failure("expected an accessible opacity toggle") }
        if expand { toggle.performClick(nil) }
        defer {
            // The second undo hides the footer, so route the restore action directly.
            if expand && !editor.alpha.isHidden { _ = toggle.sendAction(toggle.action, to: toggle.target) }
        }
        try check(editor.alpha)
    }
}
