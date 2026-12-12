import AppKit

/// Use normal AppKit drag events instead of relying on a cell's nested tracking
/// loop. The canvas can draw every intermediate value and Escape can cancel it.
final class StrokeSlider: NSSlider {
    private var track: (start: CGFloat, travel: CGFloat, offset: CGFloat, initialX: CGFloat?, initialValue: Double)?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let editor = target as? Editor, let cell = cell as? NSSliderCell else { return }
        let point = convert(event.locationInWindow, from: nil)
        let knob = cell.knobRect(flipped: isFlipped)
        // The system control size, layout direction and skin determine actual knob travel.
        let previous = doubleValue
        doubleValue = minValue
        let start = cell.knobRect(flipped: isFlipped).midX
        doubleValue = maxValue
        let travel = cell.knobRect(flipped: isFlipped).midX - start
        doubleValue = previous
        guard abs(travel) > 0 else { return }
        let onKnob = knob.insetBy(dx: -2, dy: -2).contains(point)
        track = (start, travel, onKnob ? point.x - knob.midX : 0, onKnob ? point.x : nil, previous)
        editor.beginStrokeTracking(self)
        if !onKnob { mouseDragged(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let track, let editor = target as? Editor, editor.strokeTracking?.control === self,
            editor.strokeTracking?.cancelled == false
        else { return }
        let pointer = convert(event.locationInWindow, from: nil).x
        let x = pointer - track.offset
        let fraction = min(1, max(0, (x - track.start) / track.travel))
        let value =
            pointer == track.initialX ? track.initialValue : minValue + Double(fraction) * (maxValue - minValue)
        guard abs(value - doubleValue) > 0.000_001 else { return }
        doubleValue = value
        sendAction(action, to: editor)
    }

    override func mouseUp(with event: NSEvent) {
        guard track != nil else { return }
        mouseDragged(with: event)
        track = nil
        (target as? Editor)?.endStrokeTracking(self)
    }

    override func cancelOperation(_ sender: Any?) {
        if (target as? Editor)?.cancelStrokeTracking() != true { super.cancelOperation(sender) }
    }
}

enum StrokeChange: Equatable {
    case weight(CGFloat), opacity(CGFloat), color(UInt32), style(Int)

    @discardableResult
    func apply(to mark: inout Mark) -> Bool {
        switch self {
        case .weight(let value):
            guard mark.weight != value else { return false }
            mark.weight = value
        case .opacity(let value):
            // A round trip through the percent slider can introduce a rounding error.
            guard abs(mark.opacity - value) > CGFloat.ulpOfOne else { return false }
            mark.opacity = value
        case .color(let value):
            guard mark.color != value else { return false }
            mark.color = value
        case .style(let value):
            guard mark.style != value else { return false }
            mark.style = value
        }
        return true
    }

    func preview(of original: Mark, fit: TextFit? = nil) -> Mark? {
        var mark = original
        guard apply(to: &mark) else { return nil }
        if mark.tool == .text && (mark.weight != original.weight || mark.style != original.style) {
            let fit = fit ?? TextFit(original)
            fit.resize(&mark, to: Ink.textSize(mark))
        }
        return mark
    }

    @MainActor func remember(in canvas: Canvas, for tool: Tool) {
        switch self {
        case .weight(let value): canvas.weight = value
        case .opacity(let value): canvas.opacity = value
        case .color(let value): canvas.color = value
        case .style(let value): canvas.styles[tool] = value
        }
    }
}

@MainActor final class StrokeTracking {
    let control: NSControl
    private let document: Document
    private let pageID: UUID
    private let revision: Int
    private let tool: Tool
    let index: Int?
    let inline: Bool
    let original: Mark?
    let textFit: TextFit?
    var change: StrokeChange?
    var preview: Mark?
    var cancelled = false

    init(_ control: NSControl, in editor: Editor) {
        self.control = control
        document = editor.doc
        pageID = document.page.id
        revision = document.revision
        tool = editor.canvas.tool
        index = editor.canvas.selected
        let draft = InlineText.draft(in: editor)
        inline = draft != nil
        original = draft ?? editor.canvas.selection
        // A size drag can produce many samples. Measure the starting caption just once.
        if !inline, control === editor.weight, let original, original.tool == .text {
            textFit = TextFit(original)
        } else {
            textFit = nil
        }
    }

    func isCurrent(in editor: Editor) -> Bool {
        let canvas = editor.canvas
        // Editing the saved mark would invalidate its drag preview. New shapes can still cycle styles.
        guard !canvas.isDraggingMark else { return false }
        return document === editor.doc && pageID == document.page.id && revision == document.revision
            && tool == canvas.tool && index == canvas.selected && canvas.area == nil
            && inline == InlineText.isEditing(in: editor)
    }
}

extension Editor {
    var strokePreview: (index: Int, mark: Mark)? {
        guard let tracking = strokeTracking, !tracking.cancelled, !tracking.inline,
            let index = tracking.index, let mark = tracking.preview, tracking.isCurrent(in: self)
        else { return nil }
        return (index, mark)
    }

    func beginStrokeTracking(_ control: NSControl) {
        if let old = strokeTracking { endStrokeTracking(old.control) }
        strokeTracking = StrokeTracking(control, in: self)
    }

    // The system picker owns its mouse loop. It may send no final action, or
    // pause for a long time while the pointer is stationary with the button down.
    private func finishColorOnRelease(_ tracking: StrokeTracking) {
        Task { [weak self, weak tracking] in
            while let self, let tracking, self.strokeTracking === tracking {
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.endStrokeTracking(self.swatch)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    func applyStrokeChange(_ change: StrokeChange, from control: NSControl) {
        let startedHere = strokeTracking?.control !== control
        if startedHere { beginStrokeTracking(control) }
        guard let tracking = strokeTracking, !tracking.cancelled else { return }
        let picking = control === swatch && NSEvent.pressedMouseButtons & 1 != 0
        if startedHere && picking { finishColorOnRelease(tracking) }
        // A single keyboard, accessibility or popup action is already complete.
        defer { if startedHere && !picking { endStrokeTracking(control) } }
        guard tracking.isCurrent(in: self) else {
            cancelStrokeTracking()
            return
        }
        guard tracking.change != change else { return }
        // Check the saved label once per gesture, before a preview can reflow
        // hidden text. A revision or selection change invalidates the gesture.
        if tracking.change == nil, !tracking.inline, let index = tracking.index, let mark = tracking.original,
            mark.tool == .text || mark.tool == .counter, !canvas.canEditCaption(at: index)
        {
            cancelStrokeTracking()
            return
        }
        tracking.change = change
        if tracking.inline {
            _ = InlineText.edit(in: self) { change.apply(to: &$0) }
        } else if let mark = tracking.original {
            // Always start at the original geometry. Only the final footprint
            // can extend the crop, even if the drag passed through a larger size.
            tracking.preview = change.preview(of: mark, fit: tracking.textFit)
            canvas.needsDisplay = true
        }
    }

    @discardableResult func cancelStrokeTracking() -> Bool {
        guard let tracking = strokeTracking, !tracking.cancelled else { return false }
        // Keep the cancelled gesture until its mouse-up to discard trailing actions.
        tracking.cancelled = true
        if tracking.inline, let original = tracking.original, tracking.isCurrent(in: self) {
            _ = InlineText.edit(in: self) {
                $0.weight = original.weight
                $0.opacity = original.opacity
                $0.color = original.color
                $0.style = original.style
            }
        }
        canvas.refresh()
        return true
    }

    func endStrokeTracking(_ control: NSControl) {
        guard let tracking = strokeTracking, tracking.control === control else { return }
        strokeTracking = nil
        guard !tracking.cancelled, tracking.isCurrent(in: self), let change = tracking.change else {
            canvas.refresh()
            return
        }
        change.remember(in: canvas, for: tracking.original?.tool ?? canvas.tool)
        if let mark = tracking.preview {
            canvas.edit { $0 = mark }
        } else {
            update()
        }
        if !tracking.inline { window.makeFirstResponder(canvas) }
    }
}
