import AppKit

/// Keep the scale Ink draws at the start of an edit. Both sizes are in image
/// coordinates, so a quarter turn has already swapped width and height.
struct TextFit {
    private let original: Mark
    private let naturalSize: CGSize
    let scale: CGFloat

    init(_ original: Mark, naturalSize: CGSize? = nil) {
        self.original = original
        let size = naturalSize ?? Ink.textSize(original)
        self.naturalSize = size
        let frame = original.rect
        scale = frame.isEmpty ? 1 : min(1, frame.width / size.width, frame.height / size.height)
    }

    func resize(_ mark: inout Mark, to size: CGSize) {
        let origin = mark.rect.origin
        if size == naturalSize, !original.rect.isEmpty {
            // Recover the exact corners and any extra space in a manually resized frame.
            // The inline grip may have moved the label since editing began.
            let dx = origin.x - original.rect.minX, dy = origin.y - original.rect.minY
            mark.a = original.a.shifted(dx, dy)
            mark.b = original.b.shifted(dx, dy)
        } else {
            mark.a = origin
            mark.b = origin.shifted(size.width * scale, size.height * scale)
        }
    }
}

/// An editing session belongs to a single canvas. Its only document write is the final commit.
@MainActor
final class InlineText: NSView {
    private static func session(in editor: Editor) -> InlineText? {
        editor.canvas.subviews.first { $0 is InlineText } as? InlineText
    }

    static func begin(in editor: Editor, mark: Mark, at point: CGPoint, index: Int?) {
        guard mark.tool == .text, !isEditing(in: editor), editor.window.attachedSheet == nil else { return }
        let canvas = editor.canvas
        // TextKit exposes the complete string to selection, Copy and accessibility.
        if let index, !canvas.canEditCaption(at: index) { return }
        canvas.clear()
        canvas.selected = index
        let session = InlineText(editor, mark: mark, at: point, index: index)
        canvas.addSubview(session)
        session.resizeToText()
        editor.sample(canvas.map().color(at: point))
        canvas.refresh()
        guard editor.window.makeFirstResponder(session.input) else {
            cancel(in: editor)
            return
        }
        session.input.selectAll(nil)
    }

    static func isEditing(in editor: Editor) -> Bool { session(in: editor) != nil }
    static func editedIndex(in editor: Editor) -> Int? {
        guard let session = session(in: editor), session.isCurrent else { return nil }
        return session.index
    }
    static func draft(in editor: Editor) -> Mark? { session(in: editor)?.mark }
    static func commit(in editor: Editor) { session(in: editor)?.finish(commit: true) }
    static func cancel(in editor: Editor) { session(in: editor)?.finish(commit: false) }
    static func reposition(in editor: Editor) { session(in: editor)?.place() }

    @discardableResult
    static func edit(in editor: Editor, _ change: (inout Mark) -> Void) -> Bool {
        guard let session = session(in: editor), session.isCurrent else { return false }
        change(&session.mark)
        session.resizeToText()
        editor.window.makeFirstResponder(session.input)
        return true
    }

    private weak var editor: Editor?
    private weak var document: Document?
    private let revision: Int
    private let pageID: UUID
    private let index: Int?
    private let samplePoint: CGPoint
    private var mark: Mark
    private var fit: TextFit?
    private let input = Input(frame: .zero)
    private var grip = CGRect.zero
    private var box = CGRect.zero
    private var drag: GripDrag?
    private var monitor: Any?

    private struct GripDrag {
        let start: CGPoint
        let startPixel: CGPoint
        let origin: CGPoint
        var moved = false
    }

    override var isFlipped: Bool { true }

    private init(_ editor: Editor, mark: Mark, at point: CGPoint, index: Int?) {
        self.editor = editor
        document = editor.doc
        revision = editor.doc.revision
        pageID = editor.doc.page.id
        self.index = index
        samplePoint = point
        self.mark = mark
        super.init(frame: .zero)

        input.isRichText = false
        input.importsGraphics = false
        input.isEditable = true
        input.isSelectable = true
        input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.insertionPointColor = .controlAccentColor
        input.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor.withAlphaComponent(0.5)
        ]
        input.setAccessibilityLabel("Annotation text")
        input.setAccessibilityHelp(
            "Return applies, Shift-Return adds a line, Tab inserts the color, Escape cancels.")
        input.isHorizontallyResizable = false
        input.isVerticallyResizable = false
        input.textContainer?.replaceLayoutManager(SelectionLayout())
        input.textContainer?.lineFragmentPadding = 0
        input.textContainer?.widthTracksTextView = false
        input.textContainer?.heightTracksTextView = false
        input.textContainer?.containerSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        input.string = mark.text
        addSubview(input)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        super.viewWillMove(toWindow: newWindow)
        guard let newWindow else { return }
        center.addObserver(
            self, selector: #selector(windowResigned), name: NSWindow.didResignKeyNotification, object: newWindow)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self, weak newWindow] event in
            guard let self, let editor, event.window === newWindow else { return event }
            let p = event.locationInWindow
            if hitTest(editor.canvas.convert(p, from: nil)) == nil,
                editor.footer.isHidden || !editor.footer.bounds.contains(editor.footer.convert(p, from: nil))
            {
                finish(commit: true)
            }
            return event
        }
    }

    private var isCurrent: Bool {
        guard let editor, let document, editor.doc === document, document.page.id == pageID,
            document.revision == revision
        else { return false }
        guard let index else { return true }
        return document.page.marks.indices.contains(index) && document.page.marks[index].tool == .text
    }

    private func finish(commit: Bool) {
        guard let editor, superview != nil else { return }
        drag = nil
        let canvas = editor.canvas
        let apply = commit && isCurrent && !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if apply, mark.text != input.string { resizeToText() }
        if editor.window.firstResponder === input { editor.window.makeFirstResponder(canvas) }
        removeFromSuperview()
        editor.sample(canvas.map().color(at: canvas.hover))
        guard apply else {
            canvas.refresh()
            return
        }
        if let index {
            let old = editor.doc.page.marks[index]
            canvas.selected = index
            guard
                old.text != mark.text || old.rect.origin != mark.rect.origin || old.color != mark.color
                    || old.style != mark.style || old.weight != mark.weight || old.opacity != mark.opacity
                    || old.font != mark.font
            else {
                canvas.refresh()
                return
            }
            canvas.edit { $0 = mark }
        } else {
            canvas.addMark(mark)
        }
    }

    private func oriented(_ size: CGSize) -> CGSize {
        mark.turns.isMultiple(of: 2) ? size : CGSize(width: size.height, height: size.width)
    }

    private func resizeToText() {
        mark.text = input.string
        let layout = Ink.TextLayout(mark)
        let size = oriented(layout.size)
        let fit = self.fit ?? TextFit(mark, naturalSize: size)
        self.fit = fit
        fit.resize(&mark, to: size)
        if input.font != layout.font { input.font = layout.font }
        // Native line heights vary with fallback fonts. Ink uses the tallest glyph on every line.
        if input.defaultParagraphStyle?.minimumLineHeight != layout.step {
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = layout.step
            paragraph.maximumLineHeight = layout.step
            input.defaultParagraphStyle = paragraph
            input.typingAttributes[.paragraphStyle] = paragraph
            if let storage = input.textStorage {
                storage.addAttribute(
                    .paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
            }
        }
        if let manager = input.layoutManager {
            let baseline =
                manager.numberOfGlyphs == 0
                ? manager.defaultBaselineOffset(for: layout.font) : manager.location(forGlyphAt: 0).y
            // Ink centers the fitted lines in a manually resized frame.
            let frame = oriented(mark.rect.size)
            input.textContainerInset = CGSize(
                width: layout.baseline.x + (frame.width / fit.scale - layout.size.width) / 2,
                height: layout.baseline.y - baseline + (frame.height / fit.scale - layout.size.height) / 2)
        }
        place()
    }

    /// Give TextKit the same pixel coordinates as Ink, scaling the view rather than changing the font.
    private func place() {
        guard let editor, isCurrent else {
            finish(commit: false)
            return
        }
        let canvas = editor.canvas, zoom = canvas.zoom
        let origin = canvas.screen(mark.rect.origin)
        let size = CGSize(
            width: max(mark.rect.width * zoom, mark.text.isEmpty ? 44 : 1),
            height: max(mark.rect.height * zoom, 1))
        let text = CGRect(origin: origin, size: size)
        let edge = text.insetBy(dx: -3, dy: -3)
        let handle = CGRect(
            x: edge.minX >= 18 ? edge.minX - 17 : edge.maxX + 1,
            y: edge.midY - 11, width: 16, height: 22)
        frame = edge.union(handle).insetBy(dx: -1, dy: -1)
        grip = handle.offsetBy(dx: -frame.minX, dy: -frame.minY)
        box = edge.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let rect = text.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let turns = mark.turns % 4
        let corner = CGPoint(
            x: turns == 1 || turns == 2 ? rect.maxX : rect.minX,
            y: turns == 2 || turns == 3 ? rect.maxY : rect.minY)
        let extent = oriented(rect.size)
        input.frameRotation = 0
        input.frame = CGRect(origin: corner, size: extent)
        let scale = zoom * (fit?.scale ?? 1)
        input.setBoundsSize(CGSize(width: extent.width / scale, height: extent.height / scale))
        input.frameRotation = CGFloat(turns) * 90
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, isCurrent, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: box.minX + 3, y: box.minY + 3)
        context.scaleBy(x: editor.canvas.zoom, y: editor.canvas.zoom)
        context.translateBy(x: -mark.rect.minX, y: -mark.rect.minY)
        editor.doc.draw(mark, in: context, bounds: mark.rect)
        context.restoreGState()

        let outline = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
        NSColor.black.withAlphaComponent(0.6).setStroke()
        outline.lineWidth = 2
        outline.stroke()
        mintInk.setStroke()
        outline.lineWidth = 1
        outline.stroke()
        NSColor(white: 0.12, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: grip, xRadius: 5, yRadius: 5).fill()
        mintInk.setFill()
        for x in [-2.5, 2.5] {
            for y in [-5.0, 0, 5] {
                let center = grip.middle.shifted(x, y)
                NSBezierPath(ovalIn: CGRect(origin: center, size: .zero).insetBy(dx: -1.25, dy: -1.25)).fill()
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(grip, cursor: drag == nil ? .openHand : .closedHand)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard box.contains(local) || grip.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard let canvas = editor?.canvas, isCurrent else { return }
        let point = canvas.local(event)
        drag = GripDrag(start: point, startPixel: canvas.image(point), origin: mark.rect.origin)
        window?.makeFirstResponder(input)
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let canvas = editor?.canvas, let drag, isCurrent else { return }
        let point = canvas.local(event)
        guard drag.moved || point.distance(drag.start) >= 2 else { return }
        self.drag?.moved = true
        let end = canvas.image(point)
        let dx = end.x - drag.startPixel.x, dy = end.y - drag.startPixel.y
        let p = drag.origin.shifted(dx, dy)
        let q = event.modifierFlags.contains(.control) ? p : canvas.snapPoint(p, for: .text, ignore: index)
        move(to: CGPoint(x: dx == 0 ? p.x : q.x, y: dy == 0 ? p.y : q.y))
    }

    private func move(to origin: CGPoint) {
        let current = mark.rect.origin
        guard origin != current else { return }
        mark.translate(origin.x - current.x, origin.y - current.y)
        place()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        endDrag(cancel: false)
    }

    @objc private func windowResigned(_ note: Notification) {
        endDrag(cancel: true)
    }

    @discardableResult private func endDrag(cancel: Bool) -> Bool {
        guard let drag else { return false }
        self.drag = nil
        if cancel { move(to: drag.origin) }
        window?.invalidateCursorRects(for: self)
        if drag.moved { editor?.update() }
        return true
    }

    // Ink paints the only glyphs, including emoji, boxed backgrounds, outlines and crop masks.
    // TextKit still manages selection backgrounds, input methods, insertion points and hit testing.
    private final class SelectionLayout: NSLayoutManager {
        override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {}
    }

    private final class Input: NSTextView {
        private var session: InlineText? { superview as? InlineText }
        private let history = UndoManager()
        override var undoManager: UndoManager? { history }

        override func scrollWheel(with event: NSEvent) { session?.editor?.canvas.scrollWheel(with: event) }
        override func magnify(with event: NSEvent) { session?.editor?.canvas.magnify(with: event) }

        override func didChangeText() {
            super.didChangeText()
            session?.resizeToText()
            session?.editor?.update()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, !hasMarkedText() else {
                return super.performKeyEquivalent(with: event)
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
            switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
            case (.command, "a"): selectAll(nil)
            case (.command, "c"): copy(nil)
            case (.command, "v"): paste(nil)
            case (.command, "x"): cut(nil)
            case (.command, "z"): history.undo()
            case ([.command, .shift], "z"): history.redo()
            case (.command, "\r"), (.command, "\u{3}"): session?.finish(commit: true)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }

        override func keyDown(with event: NSEvent) {
            guard !hasMarkedText(), let session, let editor = session.editor else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 53:
                guard !event.isARepeat else { return }
                if editor.cancelStrokeTracking() || session.endDrag(cancel: true) { return }
                session.finish(commit: false)
            case 36, 76:
                if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
                    insertText("\n", replacementRange: selectedRange())
                } else {
                    session.finish(commit: true)
                }
            case 48:
                let color = editor.canvas.map().color(at: session.samplePoint)
                insertText(PixelMap.format(color, as: editor.colorFormat), replacementRange: selectedRange())
            default: super.keyDown(with: event)
            }
        }
    }
}
