import AppKit
import KeyboardShortcuts
import SwiftUI

/// Arranges the focused window with a shortcut or a button, like a tiling utility.
final class SnapModule: TIEModule {
    let id = "snap"
    let name = String(localized: "Snap")
    let summary = String(localized: "Disponi le finestre a metà, terzi e quarti con scorciatoie o pulsanti.")
    let symbol = "rectangle.split.2x1"
    let requiredPermissions: [TIEPermission] = [.accessibility]

    private let mover = WindowMover()

    init() {
        #if DEBUG
        SnapAction.selfCheck()
        #endif
    }

    func start() throws {
        for action in SnapAction.allCases {
            KeyboardShortcuts.removeHandler(for: action.shortcutName) // idempotent
            KeyboardShortcuts.onKeyDown(for: action.shortcutName) { [weak self] in self?.mover.perform(action) }
        }
    }

    func stop() {
        SnapAction.allCases.forEach { KeyboardShortcuts.removeHandler(for: $0.shortcutName) }
        mover.forget()
    }

    func quickView() -> AnyView? { AnyView(SnapButtons { [mover] in mover.perform($0) }) }

    func settingsView() -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: 6) {
            ForEach(SnapAction.allCases, id: \.self) { action in
                KeyboardShortcuts.Recorder(action.title, name: action.shortcutName)
            }
            Text("Le scorciatoie sono quelle di Rectangle: se Rectangle è aperto, chiudilo per evitare conflitti.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        })
    }
}

/// Moves the front app's focused window through Accessibility (top-left origin coordinates).
final class WindowMover {
    /// Per window: where it was before we touched it, and where we last put it.
    private var history: [AXUIElement: (original: CGRect, applied: CGRect)] = [:]

    func forget() { history = [:] }

    func perform(_ action: SnapAction) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return }
        let window = focused as! AXUIElement // type checked above
        guard let current = AX.frame(window), AX.value(window, "AXFullScreen") as Bool? != true else { return }

        let areas = Self.usableAreas()
        guard let index = areas.indices.max(by: { overlap(areas[$0], current) < overlap(areas[$1], current) }) else { return }

        let past = history[window]
        // Untouched since our last move: the original stays; moved by hand: that's the new original.
        let original = past.map { close($0.applied, current) ? $0.original : current } ?? current
        let target: CGRect
        switch action {
        case .restore:
            guard let past else { return }
            target = past.original
        case .previousDisplay, .nextDisplay:
            guard areas.count > 1 else { return }
            let step = action == .nextDisplay ? 1 : areas.count - 1
            target = SnapAction.moved(current, from: areas[index], to: areas[(index + step) % areas.count])
        default:
            guard let frame = action.frame(window: current, in: areas[index]) else { return }
            target = frame
        }
        set(window, of: appElement, to: target)
        // What the app accepted, which may differ (minimum sizes).
        history[window] = action == .restore ? nil : (original, AX.frame(window) ?? target)
    }

    private func set(_ window: AXUIElement, of app: AXUIElement, to frame: CGRect) {
        // With this on (Chrome, Electron apps) moves are animated and land wrong.
        let enhanced = "AXEnhancedUserInterface" as CFString
        let wasEnhanced = AX.value(app, "AXEnhancedUserInterface") as Bool? == true
        if wasEnhanced { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) }
        defer { if wasEnhanced { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue) } }

        var origin = frame.origin, size = frame.size
        guard let position = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return }
        // Size, position, size: a window can't grow past the screen edge before it moves, nor on a smaller display.
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent)
    }

    /// Screens without menu bar and Dock, ordered left to right.
    private static func usableAreas() -> [CGRect] {
        NSScreen.screens.map { screen in
            let visible = screen.visibleFrame
            return CGRect(origin: AX.appKitPoint(CGPoint(x: visible.minX, y: visible.maxY)), size: visible.size)
        }
        .sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }
    }

    private func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }
}

/// Miniature of each layout; actions without one show a symbol.
struct SnapButtons: View {
    let perform: (SnapAction) -> Void
    @Environment(\.closePanel) private var closePanel

    private static let rows: [[SnapAction]] = [
        [.leftHalf, .rightHalf, .topHalf, .bottomHalf, .maximize, .center],
        [.topLeft, .topRight, .bottomLeft, .bottomRight, .maximizeHeight, .restore],
        [.firstThird, .centerThird, .lastThird, .firstTwoThirds, .centerTwoThirds, .lastTwoThirds],
        [.smaller, .larger, .previousDisplay, .nextDisplay],
    ]
    private static let icon = CGSize(width: 30, height: 20)

    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(Self.rows, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { button($0) }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func button(_ action: SnapAction) -> some View {
        Button {
            perform(action)
            closePanel()
        } label: {
            glyph(action).frame(width: Self.icon.width, height: Self.icon.height)
                .padding(5).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(action.title)
        .accessibilityLabel(action.title)
    }

    @ViewBuilder private func glyph(_ action: SnapAction) -> some View {
        switch action {
        case .restore: Image(systemName: "arrow.uturn.backward")
        case .smaller: Image(systemName: "minus.rectangle")
        case .larger: Image(systemName: "plus.rectangle")
        case .previousDisplay: Image(systemName: "arrow.left.to.line")
        case .nextDisplay: Image(systemName: "arrow.right.to.line")
        default:
            let screen = CGRect(origin: .zero, size: Self.icon)
            let window = screen.insetBy(dx: 8, dy: action == .maximizeHeight ? 6 : 5)
            let frame = action.frame(window: window, in: screen) ?? screen
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 1)
                RoundedRectangle(cornerRadius: 2).fill(.primary)
                    .frame(width: max(frame.width - 3, 1), height: max(frame.height - 3, 1))
                    .offset(x: frame.minX + 1.5, y: frame.minY + 1.5)
            }
            .frame(width: Self.icon.width, height: Self.icon.height, alignment: .topLeading)
        }
    }
}
