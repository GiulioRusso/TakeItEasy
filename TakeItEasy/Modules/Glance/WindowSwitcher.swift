import AppKit
import SwiftUI

/// ⌥`: cycles the windows of the front app (several VS Code / Safari windows), always centered on screen.
/// Hold ⌥, press ` to move (⇧ goes back, ← → too), release ⌥ to choose, Esc to cancel.
final class WindowSwitcher {
    private let model = WindowSwitcherModel()
    private lazy var panel: CursorPanel = {
        let panel = CursorPanel(contentView: SwitchHostingView(rootView: WindowSwitcherView(model: model)))
        panel.hasShadow = false
        return panel
    }()
    private var loadTask: Task<Void, Never>?

    private enum Key {
        static let grave: Int64 = 50, isoSection: Int64 = 10 // ` sits on 50 (ANSI) or 10 (ISO, e.g. Italian)
        static let escape: Int64 = 53, left: Int64 = 123, right: Int64 = 124, `return`: Int64 = 36
    }

    init() {
        model.onChoose = { [weak self] index in self?.commit(index) }
    }

    /// True if the key belongs to the switcher and must not reach the app.
    func handle(_ event: TapEvent) -> Bool {
        let option = event.flags.contains(.maskAlternate)
        if event.type == .flagsChanged {
            if model.active, !option { commit(model.selected) }
            return false
        }
        if model.active {
            switch event.keyCode {
            case Key.grave, Key.isoSection: model.move(event.flags.contains(.maskShift) ? -1 : 1)
            case Key.left: model.move(-1)
            case Key.right: model.move(1)
            case Key.escape: cancel()
            case Key.return: commit(model.selected)
            default: break
            }
            return true // while open, keys belong to the switcher
        }
        let others = !event.flags.intersection([.maskCommand, .maskControl]).isEmpty
        guard option, !others, !event.isRepeat, event.keyCode == Key.grave || event.keyCode == Key.isoSection else { return false }
        open(back: event.flags.contains(.maskShift))
        return true
    }

    // MARK: - ⌥` window switcher

    private func open(back: Bool) {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        model.begin(entries: [])
        loadTask?.cancel()
        loadTask = Task {
            guard let windows = try? await WindowCatalog.windows(of: [front.processIdentifier]), model.active else { return }
            let own = windows.filter(\.isShowable)
            guard own.count > 1 else { return cancel() } // nothing to switch to
            model.begin(entries: own.map { WindowSwitcherModel.Entry(window: $0, icon: front.icon) })
            model.move(back ? -1 : 1) // start on the previous window, like ⌘Tab
            present()
            for entry in model.entries {
                guard model.active else { return }
                if let image = await WindowCatalog.thumbnail(entry.window.scWindow, maxWidth: 220) { model.setImage(image, for: entry.id) }
            }
        }
    }

    /// Always in the middle of the screen in use.
    private func present() {
        guard let screen = NSScreen.main else { return }
        panel.show(centeredAt: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
    }

    private func commit(_ index: Int) {
        guard model.entries.indices.contains(index) else { return cancel() }
        let window = model.entries[index].window
        cancel()
        WindowCatalog.raise(window)
    }

    func cancel() {
        loadTask?.cancel()
        model.end()
        panel.orderOut(nil)
    }
}

// MARK: - ⌥` model & view

@Observable
final class WindowSwitcherModel {
    struct Entry: Identifiable {
        var id: CGWindowID { window.id }
        let window: CatalogWindow
        let icon: NSImage?
        var image: CGImage?
    }

    private(set) var active = false
    private(set) var entries: [Entry] = []
    private(set) var selected = 0
    var onChoose: ((Int) -> Void)?

    func begin(entries: [Entry]) {
        active = true
        self.entries = entries
        selected = 0
    }

    func end() {
        active = false
        entries = []
    }

    func move(_ step: Int) {
        guard !entries.isEmpty else { return }
        selected = (selected + step + entries.count) % entries.count
    }

    func setImage(_ image: CGImage, for id: CGWindowID) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].image = image }
    }
}

private final class SwitchHostingView: NSHostingView<WindowSwitcherView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct WindowSwitcherView: View {
    let model: WindowSwitcherModel
    private static let card = CGSize(width: 220, height: 138)
    private static let columns = 4

    var body: some View {
        let columns = Array(repeating: GridItem(.fixed(Self.card.width), spacing: 14),
                            count: max(1, min(model.entries.count, Self.columns)))
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(Array(model.entries.enumerated()), id: \.element.id) { index, entry in
                card(entry, selected: index == model.selected)
                    .onTapGesture { model.onChoose?(index) }
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 4)
        .padding(16) // room for the shadow
    }

    private func card(_ entry: WindowSwitcherModel.Entry, selected: Bool) -> some View {
        VStack(spacing: 6) {
            Group {
                if let image = entry.image {
                    Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else if let icon = entry.icon {
                    Image(nsImage: icon).resizable().frame(width: 64, height: 64).opacity(0.6)
                }
            }
            .frame(width: Self.card.width, height: Self.card.height)
            Text(entry.window.title).font(.callout).lineLimit(1).frame(width: Self.card.width)
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }
}
