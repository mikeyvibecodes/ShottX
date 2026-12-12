import AppKit
import SwiftUI

/// Store command identifiers so renamed labels and new tools survive upgrades.
struct ToolbarLayout: Codable, Equatable {
    var order: [String] = []
    var hidden: Set<String> = []

    func sorted(_ ids: [String]) -> [String] {
        var remaining = Set(ids)
        return (order + ids).filter { remaining.remove($0) != nil }
    }

    static let key = "editor.toolbar"

    init(defaults: UserDefaults = .standard) {
        if let data = defaults.data(forKey: Self.key),
            let value = try? JSONDecoder().decode(Self.self, from: data)
        {
            self = value
        }
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

@MainActor
extension Editor {
    func placeToolbar(width: CGFloat) {
        let visibleTools = toolbarButtons(tools)
        let actions = toolbarButtons(quick)
        // Reserve the leading edge for the three standard window buttons.
        // A fixed stride keeps the same drawing tools under the pointer as the
        // window grows. Four fit at 734 points and eight at 862 points.
        let stride: CGFloat = 32
        for (index, button) in actions.enumerated() {
            button.frame = NSRect(x: 96 + CGFloat(index) * stride, y: 13, width: 30, height: 26)
        }
        let dividerX = 97 + CGFloat(actions.count) * stride
        drag.frame = NSRect(x: dividerX + 8, y: 11, width: 40, height: 30)
        let readout = width - 272
        var x = dividerX + 64
        for button in visibleTools {
            button.isHidden = x + 2 * stride > readout
            if !button.isHidden {
                button.frame = NSRect(x: x, y: 13, width: 30, height: 26)
                x += stride
            }
        }
        updateOverflowIndicator()
        more.frame = NSRect(x: x, y: 13, width: 30, height: 26)
        for (index, line) in dividers.prefix(3).enumerated() {
            line.isHidden = index + 1 >= actions.count
            line.frame = NSRect(x: 127 + CGFloat(index) * stride, y: 19, width: 1, height: 14)
            line.alphaValue = 0.5
        }
        for (line, edge) in zip(dividers.suffix(2), [readout + 112, readout + 211]) {
            line.frame = NSRect(x: edge, y: 11, width: 1, height: 30)
        }
        sampleChip.frame = NSRect(x: readout + 12, y: 17, width: 18, height: 18)
        sampleChip.layer?.cornerRadius = 9
        func metric(_ button: NSButton, caption: NSTextField, x: CGFloat, width: CGFloat) {
            button.frame = NSRect(x: x, y: 23, width: width, height: 21)
            caption.frame = NSRect(x: x, y: 11, width: width, height: 14)
        }
        metric(sampleButton, caption: sampleCaption, x: readout + 36, width: 75)
        metric(sizeButton, caption: sizeCaption, x: readout + 121, width: 89)
        metric(zoomButton, caption: zoomCaption, x: readout + 221, width: 50)
    }

    private func toolbarButtons(_ buttons: [NSButton]) -> [NSButton] {
        let ids = buttons.compactMap { $0.identifier?.rawValue }
        let indexed = Dictionary(uniqueKeysWithValues: zip(ids, buttons))
        for button in buttons { button.isHidden = true }
        return toolbar.sorted(ids).compactMap { id in
            guard !toolbar.hidden.contains(id), let button = indexed[id] else { return nil }
            button.isHidden = false
            return button
        }
    }

    func customizeToolbar() {
        guard window.attachedSheet == nil else { return }
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 422, height: 460),
            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Customize Toolbar"
        sheet.isReleasedWhenClosed = false
        let groups = [tools, quick].map { $0.compactMap(ToolbarItem.init) }
        let view = ToolbarSettings(groups: groups, draft: toolbar) { [weak self, weak sheet] value in
            guard let self, let sheet else { return }
            if let value {
                toolbar = value
                toolbar.save(to: prefs)
                layout()
            }
            window.endSheet(sheet)
            window.makeFirstResponder(canvas)
        }
        sheet.contentView = NSHostingView(rootView: view)
        window.beginSheet(sheet)
    }
}

private struct ToolbarItem {
    let id: String
    let label: String
    let image: NSImage

    @MainActor init?(_ button: NSButton) {
        guard let name = button.identifier?.rawValue, let icon = button.image else { return nil }
        id = name
        label = button.toolTip ?? name
        image = icon
    }
}

private struct ToolbarSettings: View {
    let groups: [[ToolbarItem]]
    @State var draft: ToolbarLayout
    let finish: (ToolbarLayout?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ForEach(groups.indices, id: \.self) { index in
                    Section(index == 0 ? "Tools" : "Actions") {
                        let items = groups[index]
                        let ids = draft.sorted(items.map(\.id))
                        ForEach(ids, id: \.self) { id in
                            if let item = items.first(where: { $0.id == id }) {
                                row(item, ids: ids)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Restore Defaults") {
                    draft.order = []
                    draft.hidden = []
                }
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Done") { finish(draft) }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 422, height: 460)
    }

    private func row(_ item: ToolbarItem, ids: [String]) -> some View {
        let visible = Binding(
            get: { !draft.hidden.contains(item.id) },
            set: { show in
                if show { draft.hidden.remove(item.id) } else { draft.hidden.insert(item.id) }
            })
        return HStack {
            Toggle(isOn: visible) {
                Label {
                    Text(item.label)
                } icon: {
                    Image(nsImage: item.image).frame(width: 22)
                }
            }.toggleStyle(.checkbox)
            Spacer()
            ForEach([-1, 1], id: \.self) { delta in
                let up = delta < 0
                Button {
                    guard let index = ids.firstIndex(of: item.id), ids.indices.contains(index + delta) else {
                        return
                    }
                    var order = ids
                    order.swapAt(index, index + delta)
                    draft.order = draft.order.filter { !ids.contains($0) } + order
                } label: {
                    Image(systemName: up ? "chevron.up" : "chevron.down").frame(width: 20)
                }
                .accessibilityLabel("Move " + item.label + (up ? " up" : " down"))
                .disabled(item.id == (up ? ids.first : ids.last))
            }
        }
    }
}
