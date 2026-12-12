import AppKit

@MainActor
enum Inspector {
    static func text(
        window: NSWindow, value: String, counter: Bool, sampledColor: String? = nil,
        done: @escaping (String) -> Void
    ) {
        guard window.attachedSheet == nil else { return }
        let sheet = TextSheet(value: value, counter: counter, sampledColor: sampledColor)
        window.beginSheet(sheet) { response in
            if response == .OK, let text = sheet.value { done(text) }
        }
    }

    static func resize(window: NSWindow, size: CGSize, done: @escaping (CGSize) -> Void) {
        guard window.attachedSheet == nil else { return }
        let sheet = ResizeSheet(size: size)
        window.beginSheet(sheet) { response in
            if response == .OK, let size = sheet.value { done(size) }
        }
    }
}

private extension String {
    var hasOnlyDigits: Bool { allSatisfy { $0.isASCII && $0.isNumber } }
}

private class InspectorSheet: NSWindow {
    let applyButton = NSButton(title: "Apply", target: nil, action: nil)
    let note = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        applyButton.target = self
        applyButton.action = #selector(apply)
        applyButton.keyEquivalent = "\r"
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
    }

    func layout(_ rows: [NSView], width: CGFloat, focus: NSView, detail: String = "") {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let caption = NSTextField(labelWithString: detail)
        caption.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        caption.textColor = .secondaryLabelColor
        let header = NSStackView(views: [heading, NSView(), caption])

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let footer = NSStackView(views: [note, NSView(), cancel, applyButton])
        for button in [cancel, applyButton] {
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
        }

        let stack = NSStackView(views: [header] + rows + [footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.spacing = 14
        for row in stack.arrangedSubviews {
            row.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        contentView = stack
        setContentSize(stack.fittingSize)
        initialFirstResponder = focus
    }

    @objc private func apply() {
        guard applyButton.isEnabled else { return }
        sheetParent?.endSheet(self, returnCode: .OK)
    }

    override func cancelOperation(_ sender: Any?) {
        sheetParent?.endSheet(self, returnCode: .cancel)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let editor = firstResponder as? NSTextView
        if key == "\r" || key == "\u{3}" {
            guard editor?.hasMarkedText() != true else { return false }
            if flags == .command || flags == applyButton.keyEquivalentModifierMask {
                apply()
                return true
            }
        }
        if flags == .command, key == "w" {
            cancelOperation(nil)
            return true
        }
        if super.performKeyEquivalent(with: event) { return true }

        // The menu bar app may have no active Edit menu while a sheet is open.
        guard let editor else { return false }
        switch (flags, key) {
        case (.command, "a"): editor.selectAll(nil)
        case (.command, "x"): editor.cut(nil)
        case (.command, "c"): editor.copy(nil)
        case (.command, "v"): editor.paste(nil)
        case (.command, "z"): editor.undoManager?.undo()
        case ([.command, .shift], "z"): editor.undoManager?.redo()
        default: return false
        }
        return true
    }
}

private final class TextSheet: InspectorSheet, NSTextViewDelegate {
    private let editor: NSTextView
    private let counter: Bool

    private let sampledColor: String?

    init(value: String, counter: Bool, sampledColor: String?) {
        self.sampledColor = sampledColor
        self.counter = counter
        let scroll = NSTextView.scrollableTextView()
        editor = scroll.documentView as! NSTextView
        super.init(title: counter ? "Edit Counter" : (value.isEmpty ? "Add Text" : "Edit Text"))

        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true
        scroll.heightAnchor.constraint(equalToConstant: counter ? 42 : 122).isActive = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.textContainerInset = NSSize(width: 5, height: 9)
        editor.font = counter ? .monospacedDigitSystemFont(ofSize: 17, weight: .medium) : .systemFont(ofSize: 14)
        editor.setAccessibilityLabel(counter ? "Counter number" : "Annotation text")
        editor.string = value
        editor.delegate = self
        editor.selectAll(nil)
        if !counter { applyButton.keyEquivalentModifierMask = .command }
        validate()
        layout([scroll], width: counter ? 278 : 388, focus: editor)
    }

    var value: String? {
        let text = editor.string
        if counter {
            guard text.hasOnlyDigits, text.count <= 2, let number = Int(text), (0...99).contains(number)
            else { return nil }
        }
        return text.isEmpty ? nil : text
    }

    func textView(
        _ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        guard counter, let replacementString else { return true }
        return replacementString.hasOnlyDigits
    }

    func textView(_ textView: NSTextView, doCommandBy selector: ObjectiveC.Selector) -> Bool {
        guard !counter, selector == #selector(NSResponder.insertTab(_:)), let sampledColor else { return false }
        textView.insertText(sampledColor, replacementRange: textView.selectedRange())
        return true
    }

    func textDidChange(_ notification: Notification) {
        validate()
    }

    private func validate() {
        applyButton.isEnabled = value != nil
        let invalid = counter && !editor.string.isEmpty && !applyButton.isEnabled
        note.stringValue =
            invalid ? "Enter a number from 0 to 99" : (counter ? "0–99" : "Tab inserts color · ⌘Return applies")
        note.textColor = invalid ? .systemRed : .secondaryLabelColor
    }
}

private final class ResizeSheet: InspectorSheet, NSTextFieldDelegate {
    private let original: CGSize
    private let widthField = NSTextField()
    private let heightField = NSTextField()
    private let lock = NSButton(checkboxWithTitle: "Lock aspect ratio", target: nil, action: nil)
    private let percentages = [25, 50, 75, 100, 150, 200]
    private let presets: NSSegmentedControl
    private var editingWidth = true

    init(size: CGSize) {
        original = CGSize(width: size.width.rounded(), height: size.height.rounded())
        presets = NSSegmentedControl(
            labels: percentages.map { "\($0)%" }, trackingMode: .selectOne,
            target: nil, action: nil)
        super.init(title: "Resize Image")
        applyButton.title = "Resize"
        lock.state = .on
        lock.target = self
        lock.action = #selector(updateAspect)
        presets.target = self
        presets.action = #selector(scale)
        presets.controlSize = .small
        presets.segmentDistribution = .fillEqually
        presets.setContentHuggingPriority(.defaultLow, for: .horizontal)
        presets.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        presets.setAccessibilityLabel("Scale from original size")

        func dimension(_ name: String, _ field: NSTextField) -> NSStackView {
            field.delegate = self
            field.cell?.usesSingleLineMode = true
            field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            field.alignment = .right
            field.setAccessibilityLabel("\(name) in pixels")
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let units = NSTextField(labelWithString: "px")
            units.textColor = .secondaryLabelColor
            return NSStackView(views: [NSTextField(labelWithString: name), field, units])
        }
        let fields = NSStackView(views: [dimension("Width", widthField), dimension("Height", heightField)])
        fields.distribution = .fillEqually
        fields.spacing = 20
        let scaleRow = NSStackView(views: [NSTextField(labelWithString: "Scale"), presets])
        showSize(original, preset: percentages.firstIndex(of: 100))
        let detail = "Original  \(widthField.stringValue) × \(heightField.stringValue) px"
        layout([fields, lock, scaleRow], width: 376, focus: widthField, detail: detail)
    }

    private func pixels(_ field: NSTextField) -> Int? {
        let string = field.stringValue
        guard string.hasOnlyDigits, let number = Int(string), (1...Raster.maximumDimension).contains(number) else {
            return nil
        }
        return number
    }

    var value: CGSize? {
        guard let w = pixels(widthField), let h = pixels(heightField), Raster.fits(w, h) else { return nil }
        return CGSize(width: w, height: h)
    }

    func controlTextDidChange(_ notification: Notification) {
        editingWidth = notification.object as? NSTextField === widthField
        updateAspect()
    }

    @objc private func updateAspect() {
        // Always use the source ratio, so rounding one dimension never compounds.
        if lock.state == .on, let input = pixels(editingWidth ? widthField : heightField) {
            let other = editingWidth ? heightField : widthField
            let numerator = editingWidth ? original.height : original.width
            let denominator = editingWidth ? original.width : original.height
            let result = (CGFloat(input) * numerator / denominator).rounded()
            other.stringValue = String(Int(exactly: max(1, result)) ?? 0)
        }
        validate()
    }

    private func scaled(_ percentage: Int) -> CGSize {
        CGSize(
            width: max(1, (original.width * CGFloat(percentage) / 100).rounded()),
            height: max(1, (original.height * CGFloat(percentage) / 100).rounded()))
    }

    @objc private func scale() {
        let index = presets.selectedSegment
        guard percentages.indices.contains(index) else { return }
        showSize(scaled(percentages[index]), preset: index)
    }

    private func showSize(_ size: CGSize, preset: Int?) {
        // Setting integerValue can insert grouping separators into the editable string.
        widthField.stringValue = String(Int(exactly: size.width) ?? 0)
        heightField.stringValue = String(Int(exactly: size.height) ?? 0)
        validate(preset: preset)
    }

    private func validate(preset: Int? = nil) {
        let size = value
        applyButton.isEnabled = size != nil
        presets.selectedSegment = preset ?? percentages.firstIndex { scaled($0) == size } ?? -1
        if let size {
            note.textColor = .secondaryLabelColor
            let count = Int(size.width * size.height)
            note.stringValue = count == 1 ? "1 pixel" : "\(count.formatted()) pixels"
        } else {
            note.textColor = .systemRed
            note.stringValue =
                pixels(widthField) == nil || pixels(heightField) == nil
                ? "Use 1–400,000 px per side." : "Image exceeds 90 MP."
        }
    }
}
