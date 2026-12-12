import AppKit

// Editor windows share the last editable mark for the general pasteboard.
// Only an opaque token and a flattened PNG leave the process.
@MainActor
final class EditorClipboard {
    static let general = EditorClipboard(.general)
    let board: NSPasteboard
    fileprivate var copiedMark: (token: Data, changeCount: Int, mark: Mark, asset: CGImage?)?

    private var pending: (write: ClipboardWrite, image: CGImage)?

    var pendingImage: CGImage? {
        guard let pending, pending.write.isCurrent else { return nil }
        return pending.image
    }

    var image: CGImage? { pendingImage ?? readPasteboard(board) }

    // Reserve the generation before returning from Copy. A local Paste can use
    // the immutable pixels immediately while PNG encoding runs off the main thread.
    func copyImage(_ image: CGImage) -> Task<Void, Error> {
        let write = ClipboardWrite(board)
        pending = (write, image)
        let png = TransferPNG.prepare(image)
        return Task {
            defer { if pending?.write === write { pending = nil } }
            try await write.write(png)
            copiedMark = nil
        }
    }

    init(_ board: NSPasteboard) {
        self.board = board
    }
}

extension Canvas {
    private static let markType = NSPasteboard.PasteboardType("app.shottx.desktop.mark-token")

    @objc func copy(_ sender: Any?) {
        // Edit → Copy can transfer an editable object. The toolbar always
        // exports the rendered image, restricted to a marquee if present.
        guard area == nil, selection != nil else {
            editor.run("copy")
            return
        }
        guard editor.prepareForOutput(), let mark = selection else { return }
        guard writeMark(mark, to: editor.clipboard) else {
            NSSound.beep()
            return
        }
        editor.escapeActions.didCopy(in: doc)
    }

    @objc func cut(_ sender: Any?) {
        cut(to: editor.clipboard, onError: showError)
    }

    @discardableResult
    func cut(
        to clipboard: EditorClipboard, prepare: @MainActor (CGImage) -> TransferPNG = { TransferPNG.prepare($0) },
        onError: @escaping @MainActor (Error) -> Void
    ) -> Task<Void, Never>? {
        guard editor.pendingCut == nil, editor.prepareForOutput() else { return nil }
        if let selection {
            guard writeMark(selection, to: clipboard) else {
                NSSound.beep()
                return nil
            }
            remove()
            editor.escapeActions.didCopy(in: doc)
            return nil
        }
        guard let area, !area.isEmpty, !area.integral.contains(crop), let image = doc.rendered(area) else {
            editor.notify("Select part of the image to cut.")
            return nil
        }
        let target = doc, version = target.revision
        // Reserve the board now so a later copy wins even before our task starts.
        let write = ClipboardWrite(clipboard.board)
        let png = prepare(image)
        let task = Task { [weak self, weak editor] in
            defer {
                editor?.pendingCut = nil
                editor?.pasteAfterCut = false
                // Completed recognition can now update this document and its undo stack.
                editor?.update()
            }
            do {
                try await write.write(png)
                editor?.escapeActions.didCopy(in: target)
                guard let self, let editor, !editor.editInProgress, editor.doc === target,
                    target.revision == version, self.area == area, self.selected == nil
                else { return }
                let rect = area.offsetBy(dx: -self.crop.minX, dy: -self.crop.minY)
                guard let whole = target.rendered(), let cut = Raster.cut(whole, rect: rect) else {
                    editor.warning("Copied the selection, but couldn’t remove it from the image.")
                    return
                }
                editor.replace(cut)
                editor.escapeActions.didCopy(in: target)
                // A quick ⌘X, ⌘V should use this snapshot, never the old
                // pasteboard owner or another document after a focus change.
                if editor.pasteAfterCut { self.overlay(image) }
            } catch { onError(error) }
        }
        editor.pendingCut = task
        return task
    }

    @objc func paste(_ sender: Any?) {
        guard editor.pendingCut == nil else {
            editor.pasteAfterCut = true
            return
        }
        paste(from: editor.clipboard)
    }

    func paste(from clipboard: EditorClipboard) {
        if let image = clipboard.pendingImage {
            overlay(image)
            return
        }
        let board = clipboard.board
        if let copy = clipboard.copiedMark, copy.changeCount == board.changeCount,
            board.data(forType: Self.markType) == copy.token
        {
            var mark = copy.mark
            if let asset = copy.asset {
                // Repeated pastes into another document can share one immutable image.
                mark.asset = doc.assets.first(where: { $0.value === asset })?.key ?? doc.add(asset)
            }
            insertCopy(mark)
            return
        }
        clipboard.copiedMark = nil
        if let bitmap = readPasteboard(board) {
            overlay(bitmap)
        } else if let text = board.string(forType: .string), !text.isEmpty {
            var mark = make(.text, .zero, .zero)
            mark.text = text
            let size = Ink.textSize(mark)
            let target = area ?? crop
            let scale = min(1, target.width / size.width, target.height / size.height)
            let width = size.width * scale, height = size.height * scale
            mark.a = target.middle.shifted(-width / 2, -height / 2)
            mark.b = mark.a.shifted(width, height)
            tool = .select
            addMark(mark)
        } else {
            NSSound.beep()
        }
    }

    override func selectAll(_ sender: Any?) {
        clear()
        tool = .select
        area = crop
        refresh()
    }

    private func hasCover(above index: Int, intersecting visible: CGRect) -> Bool {
        // A crossing line should not lock two drawing strokes together. Check
        // stroke coverage when the underlying object carries text or image data.
        let layer = doc.page.marks[index]
        let checkStrokes = layer.asset != nil || layer.tool == .text || layer.tool == .counter
        for later in doc.page.marks.dropFirst(index + 1) {
            if later.tool == .blur {
                if (later.visibleMask?.intersection(later.rect) ?? later.rect).intersects(visible) { return true }
            } else if later.coversContent(in: visible, includeStrokes: checkStrokes) {
                return true
            }
        }
        return false
    }

    // A clipped copy can be flattened. Editing or refitting a label always
    // uses the entire string, even when the crop later expands past its mask.
    func canEditCaption(at index: Int) -> Bool {
        guard doc.page.marks.indices.contains(index) else { return false }
        let mark = doc.page.marks[index]
        guard mark.tool == .text || mark.tool == .counter else { return false }
        let visible = copyBounds(for: mark)
        guard !visible.isEmpty, visible.contains(mark.rect) else {
            editor.warning("This label is cropped. Uncrop the image to edit the full label.")
            return false
        }
        guard !hasCover(above: index, intersecting: visible) else {
            editor.warning("Another layer covers this label. Add a new label to keep the hidden text private.")
            return false
        }
        return true
    }

    // An editable annotation may still contain concealed text or original pixels.
    // A standalone PNG or private paste token would bypass the visible cover.
    func canExtractLayer(at index: Int) -> Bool {
        guard doc.page.marks.indices.contains(index) else { return false }
        let visible = copyBounds(for: doc.page.marks[index])
        guard !hasCover(above: index, intersecting: visible) else {
            editor.warning(
                "Another layer covers this annotation. Select the visible area to copy it, or rasterize before moving it."
            )
            return false
        }
        return true
    }

    // Document.insert keeps overlays below every annotation. Reordering
    // them within that layer cannot raise them above a redaction.
    func canRaiseLayer(at index: Int) -> Bool {
        let marks = doc.page.marks
        guard marks.indices.contains(index), marks[index].tool != .blur else { return false }
        if marks[index].tool == .overlay {
            return marks.dropFirst(index + 1).contains { $0.tool == .overlay }
        }
        return index < marks.count - 1 && canExtractLayer(at: index)
    }

    func duplicate() {
        if let selection, let selected {
            guard canExtractLayer(at: selected) else { return }
            insertCopy(selection)
        } else if let area, let bitmap = doc.rendered(area) {
            let mark = Mark(tool: .overlay, a: area.origin, b: area.endPoint, asset: doc.add(bitmap))
            insertCopy(mark)
        }
    }

    private func insertCopy(_ original: Mark) {
        // Stagger successive pastes, including marks copied from a different crop.
        let step: CGFloat = 12
        var dx = step, dy = step
        let visible = original.visibleMask.map { original.footprint.intersection($0) } ?? original.footprint
        if !visible.isEmpty, !visible.offsetBy(dx: dx, dy: dy).intersects(crop) {
            let center = original.visibleMask == nil ? original.rect.middle : visible.middle
            dx = crop.midX - center.x
            dy = crop.midY - center.y
        }
        for mark in doc.page.marks where mark.tool == original.tool {
            if mark.a == original.a.shifted(dx, dy), mark.b == original.b.shifted(dx, dy) {
                dx += step
                dy += step
            }
        }
        var mark = original
        mark.translate(dx, dy)
        tool = .select
        addMark(mark)
    }

    func writeMark(_ mark: Mark, to clipboard: EditorClipboard) -> Bool {
        guard !editor.editInProgress else { return false }
        if let selected, !canExtractLayer(at: selected) { return false }
        let asset = mark.asset.flatMap { doc.assets[$0] }
        let box = copyBounds(for: mark)
        guard mark.asset == nil || asset != nil, !box.isEmpty,
            let image = Raster.render(
                size: box.size,
                draw: { context in
                    context.translateBy(x: -box.minX, y: -box.minY)
                    doc.draw(mark, in: context, bounds: crop)
                }), let png = try? Export.png(image)
        else { return false }

        let token = Data(UUID().uuidString.utf8)
        let item = NSPasteboardItem()
        guard item.setData(token, forType: Self.markType), item.setData(png, forType: .png) else { return false }
        let board = clipboard.board
        board.clearContents()
        guard board.writeObjects([item]) else { return false }
        // Uncrop in a receiving document must never recover pixels or text from
        // outside this crop. Store exactly the same visible content as the PNG.
        let clippedContent =
            (asset != nil || mark.tool == .text || mark.tool == .counter) && !box.contains(mark.rect)
        let clippedInk = mark.tool == .pen && !box.contains(mark.footprint)
        if clippedContent || clippedInk {
            let visible = Mark(
                tool: mark.tool == .blur ? .blur : .overlay, a: box.origin, b: box.endPoint,
                isolatedText: mark.isolatedText)
            clipboard.copiedMark = (token, board.changeCount, visible, image)
        } else {
            clipboard.copiedMark = (token, board.changeCount, mark, asset)
        }
        return true
    }

    // A spotlight paints outside its handle rectangle. Arrowheads, automatic
    // bends and measurement labels can also extend beyond the selection box.
    private func copyBounds(for mark: Mark) -> CGRect {
        let bounds = mark.visibleMask.map { crop.intersection($0) } ?? crop
        let box: CGRect
        switch mark.tool {
        case .spotlight:
            return bounds
        case .arrow:
            var frame = mark.footprint
            if mark.style == 4, mark.bend == nil {
                let control = mark.rect.middle.shifted((mark.b.y - mark.a.y) * 0.4, (mark.a.x - mark.b.x) * 0.4)
                frame = frame.union(CGRect(origin: control, size: .zero))
            }
            let pad = 10 + 4 * mark.weight
            box = frame.insetBy(dx: -pad, dy: -pad)
        case .ruler:
            let font = NSFont.monospacedSystemFont(ofSize: 10 + mark.weight, weight: .medium)
            let width = (mark.text as NSString).size(withAttributes: [.font: font]).width
            box = mark.footprint.insetBy(dx: -width - 24, dy: -font.pointSize - 18)
        case .guide:
            let radius = max(1, mark.weight / 3) / 2
            box = mark.rect.insetBy(dx: -radius, dy: -radius)
        case .line, .pen:
            box = mark.footprint
        default:
            box = mark.rect
        }
        return box.integral.intersection(bounds)
    }
}
