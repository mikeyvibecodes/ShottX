import AppKit

extension Editor {
    func text(at point: CGPoint, index: Int? = nil) {
        guard window.attachedSheet == nil else { return }
        InlineText.commit(in: self)
        if let index, !doc.page.marks.indices.contains(index) { return }
        let mark = index.map { doc.page.marks[$0] } ?? canvas.make(.text, point, point)
        if mark.tool == .text {
            InlineText.begin(in: self, mark: mark, at: point, index: index)
        } else if mark.tool == .counter, let index {
            guard canvas.canEditCaption(at: index) else { return }
            let target = doc, revision = doc.revision
            Inspector.text(window: window, value: mark.text, counter: true) { [weak self] value in
                guard let self, doc === target, target.revision == revision else { return }
                canvas.selected = index
                if value != mark.text { canvas.edit { $0.text = value } }
                window.makeFirstResponder(canvas)
            }
        }
    }
    func redact(_ r: CGRect, mode: Int) {
        guard !r.isEmpty, doc.page.crop.contains(r) else { return }
        if doc.page.marks.contains(where: { mark in
            mark.tool == .overlay && (mark.visibleMask?.intersection(mark.rect) ?? mark.rect).intersects(r)
        }) {
            warning("Redaction not applied. Rasterize the overlay with ⇧⌘R first.")
            return
        }
        if doc.page.marks.contains(where: { $0.coversContent(in: r.integral) }) {
            warning("Redaction not applied. Rasterize the overlapping artwork with ⇧⌘R first.")
            return
        }
        guard let input = doc.redactionSource(r) else {
            warning("Redaction not applied. Try a smaller area.")
            return
        }
        // Commit a solid mask before starting Vision. Rapid exports and intermediate
        // undo states remain covered even when recognition fails or finishes out of order.
        let target = doc
        guard
            let cover = Raster.render(
                size: CGSize(width: 1, height: 1),
                draw: { ctx in
                    ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
                })
        else {
            warning("Redaction not applied. The cover could not be created.")
            return
        }
        let token = target.add(cover)
        var mark = canvas.make(.blur, r.origin, r.endPoint)
        mark.opacity = 1
        mark.style = mode
        if mode >= 2 { mark.isolatedText = true }
        mark.asset = token
        canvas.addMark(mark)
        Task {
            do {
                let result = try await Recognition.redact(
                    input, erase: mode % 2 == 1, textOnly: mode >= 2, isolateText: true)
                if result === input && mode >= 2 {
                    warning("No text found. Kept a solid cover.")
                    return
                }
                resolveRedaction(in: target, token: token, result: result)
            } catch { showError(error) }
        }
    }
    private func confirmRasterize() {
        let target = doc, revision = target.revision
        let alert = NSAlert()
        alert.messageText = "Rasterize this image?"
        alert.informativeText =
            "The visible image becomes one layer. Cropped pixels, editable annotations and undo history for this image will be discarded."
        let confirm = alert.addButton(withTitle: "Rasterize")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, doc === target else { return }
            guard target.revision == revision else {
                notify("The image changed. Review it before rasterizing.")
                return
            }
            guard target.rasterize() else {
                notify("Cannot render this image")
                return
            }
            reset()
        }
    }

    func replace(_ image: CGImage?) {
        guard let image else {
            notify("The resulting image is too large or empty.")
            return
        }
        doc.replace(image)
        reset()
    }
    func reset() {
        canvas.pixels = nil
        contrastKey = nil
        canvas.choose(.select)
        canvas.fit()
    }

    private func runEditingCommand(_ id: String) {
        cancelStrokeTracking()
        if !["zoomIn", "zoomOut", "fit", "actual", "units", "colorFormat"].contains(id),
            !id.hasPrefix("color.")
        {
            InlineText.commit(in: self)
        }
        let c = canvas
        if id == "tool.blur", let area = c.area {
            c.styles[.blur] = 0
            redact(area, mode: 0)
            return
        }
        if id.hasPrefix("tool."), let t = Tool(rawValue: String(id.dropFirst(5))) {
            c.choose(t)
            return
        }
        if id.hasPrefix("color.") {
            colorFormat = String(id.dropFirst(6))
            sample(lastColor)
            return
        }
        switch id {
        case "toolbar": customizeToolbar()
        case "more": showMore()
        case "colorFormat":
            let m = NSMenu()
            for name in ["HEX", "RGB", "HSL", "OKLCH", "Swift", "CSS"] {
                let b = m.addItem(withTitle: name, action: #selector(chosen(_:)), keyEquivalent: "")
                b.target = self
                b.representedObject = "color." + name
                b.state = colorFormat == name ? .on : .off
            }
            m.popUp(positioning: nil, at: .zero, in: sampleButton)
        case "contrast":
            apca.toggle()
            contrastKey = nil
            update()
        case "units": c.toggleUnits()
        case "zoomIn": c.scale(1.3)
        case "zoomOut": c.scale(1 / 1.3)
        case "fit", "actual": c.fit(actual: id == "actual")
        case "zoomSelection": if let area = c.area ?? c.selection?.rect { c.fit(area) }
        case "undo", "redo":
            let old = c.crop, asset = doc.page.base
            c.clear()
            doc.undo(id == "redo")
            if asset != doc.page.base || old != c.crop { reset() } else { c.refresh() }
        case "duplicate": c.duplicate()
        case "delete": c.remove()
        case "front":
            if let i = c.selected, c.canRaiseLayer(at: i) {
                let old = doc.page
                let m = doc.page.marks.remove(at: i)
                c.selected = doc.insert(m)
                doc.commit(old)
                c.refresh()
            }
        case "pasteOverlay":
            if pendingCut != nil {
                pasteAfterCut = true
                return
            }
            if let bitmap = clipboard.image {
                c.overlay(bitmap)
            } else {
                notify("Copy an image first")
            }
        case "snap":
            c.snap.toggle()
            notify(c.snap ? "Snapping on" : "Snapping off")
        case "similar":
            c.similar.toggle()
            notify(c.similar ? "Snap to matching objects" : "Snap to all objects")
        case "crop":
            if let box = c.area, !box.isEmpty {
                doc.crop(to: box)
                reset()
            }
        case "uncrop":
            doc.uncrop()
            reset()
        case "adjust":
            if let box = c.area {
                let r = c.map().adjust(box).intersection(c.crop)
                if !r.isEmpty {
                    c.area = r
                    c.refresh()
                }
            }
        case "imprint":
            if let box = c.area {
                var m = c.make(.text, box.origin, box.endPoint)
                m.text = c.dimensions(box)
                m.style = 1
                let size = Ink.textSize(m)
                m.a = box.middle.shifted(-size.width / 2, -size.height / 2)
                m.b = m.a.shifted(size.width, size.height)
                c.addMark(m)
            }
        case "blur", "erase", "blurText", "eraseText":
            let mode = ["blur", "erase", "blurText", "eraseText"].firstIndex(of: id) ?? 0
            c.styles[.blur] = mode
            if let r = c.area { redact(r, mode: mode) } else { c.choose(.blur) }
        case "rotate", "rotateBack":
            doc.rotate(clockwise: id == "rotate")
            reset()
        case "merge": replace(doc.rendered())
        case "rasterize": confirmRasterize()
        case "cutout":
            let target = doc, rev = doc.revision
            if let image = doc.rendered() {
                Task {
                    do {
                        let result = try await Recognition.cutout(image)
                        guard doc === target, doc.revision == rev, !editInProgress else {
                            warning("The image changed. Finish editing and try Remove Background again.")
                            return
                        }
                        replace(result)
                    } catch { showError(error) }
                }
            }
        case "backdrop":
            let target = doc, rev = doc.revision
            if let bitmap = doc.rendered() {
                Backdrop.present(for: window, image: bitmap) { [weak self] result in
                    if self?.doc === target && target.revision == rev { self?.replace(result) }
                }
            }
        case "resize":
            let target = doc, rev = doc.revision
            Inspector.resize(window: window, size: c.crop.size) { [weak self] size in
                guard let self, self.doc === target, rev == target.revision, let bitmap = target.rendered() else {
                    return
                }
                self.replace(Raster.resize(bitmap, size: size))
            }
        case "append", "help": appAction(id)
        default: return
        }
    }

    // The document still contains the old pixels during a drag. Check before
    // cancelling a slider or committing inline text, which could discard its preview.
    func prepareForOutput() -> Bool {
        guard pendingCut == nil else {
            warning("Wait for Cut to finish before exporting.")
            return false
        }
        if canvas.isDragging || strokeTracking?.cancelled == false {
            notify("Finish dragging, then try again.")
            return false
        }
        InlineText.commit(in: self)
        return true
    }

    func imageForDrag() -> CGImage? {
        guard prepareForOutput() else { return nil }
        return doc.rendered(canvas.area)
    }

    final class EscapeActions {
        private final class CopyRequest {
            weak var document: Document?
            let editRevision: Int

            init(_ document: Document) {
                self.document = document
                editRevision = document.editRevision
            }

            func matches(_ current: Document) -> Bool {
                document === current && editRevision == current.editRevision
            }
        }

        private let settings: UserDefaults
        private weak var pendingCopy: CopyRequest?
        private var completedCopy: CopyRequest?

        init(settings: UserDefaults) { self.settings = settings }

        func shouldCopy(_ document: Document) -> Bool {
            settings.bool(forKey: "escCopy") && pendingCopy?.matches(document) != true
                && completedCopy?.matches(document) != true
        }

        var shouldSave: Bool { settings.bool(forKey: "escSave") }

        func didCopy(in document: Document) {
            pendingCopy = nil
            completedCopy = CopyRequest(document)
        }

        // Output retains the completion until the requested transfer succeeds.
        // Dropping it on failure releases the pending request automatically.
        func beginCopy(in document: Document) -> () -> Void {
            let request = CopyRequest(document)
            pendingCopy = request
            return { [weak self] in
                guard let self, pendingCopy === request else { return }
                completedCopy = request
                pendingCopy = nil
            }
        }

        func clearCopy() {
            pendingCopy = nil
            completedCopy = nil
        }
    }

    func run(_ id: String) {
        switch id {
        case "cutArea":
            if canvas.area != nil { canvas.cut(nil) }
        case "gif":
            guard prepareForOutput() else { return }
            guard let (before, after) = doc.comparisonFrames(in: canvas.area) else {
                notify(
                    canvas.area == nil
                        ? "Add a visible image overlay first" : "Select an area with a visible overlay")
                return
            }
            Output.pendingExports.start("saveAs", onError: showError) { [self] in
                if try await Export.saveGIF(before: before, after: after, window: window) != nil {
                    notify("Comparison saved")
                }
            }
        case "escape":
            if cancelStrokeTracking() { return }
            if canvas.isDragging {
                canvas.cancelOperation(nil)
                return
            }
            if InlineText.isEditing(in: self) {
                InlineText.cancel(in: self)
                return
            }
            guard prepareForOutput() else { return }
            let copy = escapeActions.shouldCopy(doc)
            if escapeActions.shouldSave {
                if copy, let image = doc.rendered() {
                    output("copy", image, doc.page.scale, doc.page.source, {})
                }
                run("save")
            } else if copy {
                run("wholeCopy")
            } else {
                escapeActions.clearCopy()
                window.orderOut(nil)
            }
        case "copy", "wholeCopy", "save", "saveAs", "pin", "print", "upload", "read", "ocr":
            guard prepareForOutput() else { return }
            let region = id == "wholeCopy" ? nil : canvas.area
            guard let image = doc.rendered(region) else {
                notify("Cannot render this image")
                return
            }
            if ["read", "ocr", "upload"].contains(id) || (id == "copy" && region != nil) {
                output(id, image, doc.page.scale, doc.page.source, escapeActions.beginCopy(in: doc))
                return
            }
            let target = doc, revision = doc.revision
            let selection = canvas.area
            let hide = region == nil && ["copy", "wholeCopy", "save"].contains(id)
            output(id == "wholeCopy" ? "copy" : id, image, doc.page.scale, doc.page.source) { [weak self] in
                guard let self, hide, !editInProgress, doc === target, target.revision == revision,
                    canvas.area == selection
                else {
                    return
                }
                escapeActions.clearCopy()
                window.orderOut(nil)
            }
        default: runEditingCommand(id)
        }
    }
}
