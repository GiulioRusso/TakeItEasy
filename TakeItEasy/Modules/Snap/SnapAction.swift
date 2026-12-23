import AppKit
import KeyboardShortcuts

/// A window layout. Default shortcuts are Rectangle's "recommended" set (⌃⌥…).
/// Raw values name the stored shortcuts ("snap.<raw>"): don't rename them.
enum SnapAction: String, CaseIterable {
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case firstThird, centerThird, lastThird
    case firstTwoThirds, centerTwoThirds, lastTwoThirds
    case maximize, maximizeHeight, center
    case smaller, larger, restore
    case previousDisplay, nextDisplay

    var title: String {
        switch self {
        case .leftHalf: String(localized: "Metà sinistra")
        case .rightHalf: String(localized: "Metà destra")
        case .topHalf: String(localized: "Metà superiore")
        case .bottomHalf: String(localized: "Metà inferiore")
        case .topLeft: String(localized: "In alto a sinistra")
        case .topRight: String(localized: "In alto a destra")
        case .bottomLeft: String(localized: "In basso a sinistra")
        case .bottomRight: String(localized: "In basso a destra")
        case .firstThird: String(localized: "Primo terzo")
        case .centerThird: String(localized: "Terzo centrale")
        case .lastThird: String(localized: "Ultimo terzo")
        case .firstTwoThirds: String(localized: "Primi due terzi")
        case .centerTwoThirds: String(localized: "Due terzi centrali")
        case .lastTwoThirds: String(localized: "Ultimi due terzi")
        case .maximize: String(localized: "Ingrandisci")
        case .maximizeHeight: String(localized: "Altezza massima")
        case .center: String(localized: "Centra")
        case .smaller: String(localized: "Più piccola")
        case .larger: String(localized: "Più grande")
        case .restore: String(localized: "Ripristina")
        case .previousDisplay: String(localized: "Schermo precedente")
        case .nextDisplay: String(localized: "Schermo successivo")
        }
    }

    private var defaultShortcut: KeyboardShortcuts.Shortcut {
        let key: KeyboardShortcuts.Key = switch self {
        case .leftHalf, .previousDisplay: .leftArrow
        case .rightHalf, .nextDisplay: .rightArrow
        case .topHalf, .maximizeHeight: .upArrow
        case .bottomHalf: .downArrow
        case .topLeft: .u
        case .topRight: .i
        case .bottomLeft: .j
        case .bottomRight: .k
        case .firstThird: .d
        case .centerThird: .f
        case .lastThird: .g
        case .firstTwoThirds: .e
        case .centerTwoThirds: .r
        case .lastTwoThirds: .t
        case .maximize: .return
        case .center: .c
        case .smaller: .minus
        case .larger: .equal
        case .restore: .delete
        }
        var modifiers: NSEvent.ModifierFlags = [.control, .option]
        if self == .maximizeHeight { modifiers.insert(.shift) }
        if self == .previousDisplay || self == .nextDisplay { modifiers.insert(.command) }
        return .init(key, modifiers: modifiers)
    }

    var shortcutName: KeyboardShortcuts.Name { .init("snap.\(rawValue)", default: defaultShortcut) }

    private static let step: CGFloat = 30 // smaller / larger, in points

    /// New frame for `window` on a screen whose usable area is `area` (both top-left origin).
    /// Nil for actions that aren't a layout on the same screen (restore, other display).
    func frame(window: CGRect, in area: CGRect) -> CGRect? {
        /// Fractions of the usable area.
        func part(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: (area.minX + x * area.width).rounded(), y: (area.minY + y * area.height).rounded(),
                   width: (width * area.width).rounded(), height: (height * area.height).rounded())
        }
        /// Thirds follow the long side: columns on a landscape screen, rows on a portrait one.
        func strip(_ start: CGFloat, _ length: CGFloat) -> CGRect {
            area.width >= area.height ? part(start, 0, length, 1) : part(0, start, 1, length)
        }
        func resized(_ delta: CGFloat) -> CGRect {
            let width = min(max(window.width + delta, 200), area.width)
            let height = min(max(window.height + delta, 150), area.height)
            return CGRect(x: min(max(window.midX - width / 2, area.minX), area.maxX - width).rounded(),
                          y: min(max(window.midY - height / 2, area.minY), area.maxY - height).rounded(),
                          width: width, height: height)
        }
        return switch self {
        case .leftHalf: part(0, 0, 0.5, 1)
        case .rightHalf: part(0.5, 0, 0.5, 1)
        case .topHalf: part(0, 0, 1, 0.5)
        case .bottomHalf: part(0, 0.5, 1, 0.5)
        case .topLeft: part(0, 0, 0.5, 0.5)
        case .topRight: part(0.5, 0, 0.5, 0.5)
        case .bottomLeft: part(0, 0.5, 0.5, 0.5)
        case .bottomRight: part(0.5, 0.5, 0.5, 0.5)
        case .firstThird: strip(0, 1.0 / 3)
        case .centerThird: strip(1.0 / 3, 1.0 / 3)
        case .lastThird: strip(2.0 / 3, 1.0 / 3)
        case .firstTwoThirds: strip(0, 2.0 / 3)
        case .centerTwoThirds: strip(1.0 / 6, 2.0 / 3)
        case .lastTwoThirds: strip(1.0 / 3, 2.0 / 3)
        case .maximize: area
        case .maximizeHeight: CGRect(x: window.minX, y: area.minY, width: window.width, height: area.height)
        case .center: CGRect(x: (area.midX - window.width / 2).rounded(), y: (area.midY - window.height / 2).rounded(),
                             width: window.width, height: window.height)
        case .smaller: resized(-Self.step)
        case .larger: resized(Self.step)
        case .restore, .previousDisplay, .nextDisplay: nil
        }
    }

    /// Same relative place on another screen; the size is kept unless it doesn't fit.
    static func moved(_ window: CGRect, from: CGRect, to: CGRect) -> CGRect {
        let size = CGSize(width: min(window.width, to.width), height: min(window.height, to.height))
        func share(_ offset: CGFloat, _ free: CGFloat) -> CGFloat { free > 0 ? min(max(offset / free, 0), 1) : 0.5 }
        return CGRect(x: (to.minX + share(window.minX - from.minX, from.width - window.width) * (to.width - size.width)).rounded(),
                      y: (to.minY + share(window.minY - from.minY, from.height - window.height) * (to.height - size.height)).rounded(),
                      width: size.width, height: size.height)
    }

    #if DEBUG
    static func selfCheck() {
        let area = CGRect(x: 0, y: 30, width: 1200, height: 800)
        let window = CGRect(x: 100, y: 100, width: 400, height: 300)
        assert(SnapAction.leftHalf.frame(window: window, in: area) == CGRect(x: 0, y: 30, width: 600, height: 800))
        assert(SnapAction.bottomRight.frame(window: window, in: area) == CGRect(x: 600, y: 430, width: 600, height: 400))
        assert(SnapAction.lastThird.frame(window: window, in: area) == CGRect(x: 800, y: 30, width: 400, height: 800))
        assert(SnapAction.center.frame(window: window, in: area) == CGRect(x: 400, y: 280, width: 400, height: 300))
        assert(SnapAction.larger.frame(window: area, in: area) == area)
        assert(SnapAction.restore.frame(window: window, in: area) == nil)
        let other = CGRect(x: 1200, y: 0, width: 600, height: 400)
        assert(moved(CGRect(x: 800, y: 530, width: 400, height: 300), from: area, to: other) == CGRect(x: 1400, y: 100, width: 400, height: 300))
    }
    #endif
}
