import AppKit
import OSLog

// MARK: - System ⌘Tab preview

/// Follows the system ⌘Tab switcher and shows the selected app's windows in a bubble above its icon.
/// The selection and icon position come from the Dock's accessibility tree (the switcher lives in the Dock);
/// it is polled while ⌘ is held, so it also follows the mouse and a switcher that appears late.
/// If macOS doesn't expose them, we track the selection ourselves from the key presses, using recent-use order.
final class CommandTabPreview {
    private let bubble = WindowBubble()
    private var active = false
    private var index = 0
    private var order: [NSRunningApplication] = []
    private var recent: [pid_t] = [] // most recently activated first
    private var activationObserver: NSObjectProtocol?
    private var updateTask: Task<Void, Never>?
    private static let log = Logger(subsystem: "take-it-easy", category: "glance")
    /// The system switcher appears after a short hold; a quick ⌘Tab shouldn't flash a bubble.
    private static let poll: Duration = .milliseconds(100)
    /// Polls without a readable switcher before we guess the selection ourselves.
    private static let patience = 5

    /// Idempotent.
    func start() {
        guard activationObserver == nil else { return }
        recent = Self.zOrderPIDs()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated {
                self?.recent.removeAll { $0 == pid }
                self?.recent.insert(pid, at: 0)
            }
        }
        bubble.model.onRaise = { [weak self] window in
            self?.end()
            WindowCatalog.raise(window)
        }
        bubble.model.onClose = { [weak self] window in
            if WindowCatalog.close(window) { self?.bubble.remove(window.id) }
        }
    }

    func stop() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        end()
    }

    /// True if the key was used to move inside the bubble and the system switcher must not see it.
    func observe(_ event: TapEvent) -> Bool {
        let command = event.flags.contains(.maskCommand)
        if event.type == .flagsChanged {
            if active, !command { release() }
            return false
        }
        guard command, event.flags.intersection([.maskControl, .maskAlternate]).isEmpty else { return false }
        if active, bubble.isVisible {
            let inside = bubble.model.selection != nil
            switch event.keyCode {
            case 126: // ↑ into the windows (swallowed: the system would open Exposé)
                if !inside { bubble.model.moveSelection(0) }
                return true
            case 125 where inside: // ↓ back to the apps
                bubble.model.selection = nil
                return true
            case 123 where inside, 124 where inside:
                bubble.model.moveSelection(event.keyCode == 123 ? -1 : 1)
                return true
            default:
                break
            }
        }
        switch event.keyCode {
        case 48: // Tab
            bubble.model.selection = nil // on to another app
            let back = event.flags.contains(.maskShift)
            if !active {
                active = true
                order = appOrder()
                index = back ? order.count - 1 : 1
                follow()
            } else if !order.isEmpty {
                index = (index + (back ? -1 : 1) + order.count) % order.count
            }
        case 53: end() // Esc cancels the system switcher too
        case 123, 124: // ← → move the system selection
            guard active, !order.isEmpty else { return false }
            index = (index + (event.keyCode == 123 ? -1 : 1) + order.count) % order.count
        default:
            break
        }
        return false
    }

    /// ⌘ released: open the window chosen in the bubble, if any.
    private func release() {
        let window = bubble.model.selected
        end()
        guard let window else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(100)) // after the system activated the app
            WindowCatalog.raise(window)
        }
    }

    /// Keeps the bubble on the selected icon until ⌘ is released.
    private func follow() {
        updateTask?.cancel()
        updateTask = Task {
            var shown: (pid: pid_t, anchor: CGRect)?
            var showTask: Task<Void, Never>?
            var misses = 0
            var found = false
            defer { showTask?.cancel() }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.poll)
                guard !Task.isCancelled, active else { return }
                guard NSEvent.modifierFlags.contains(.command) else { return release() }
                let next = target(found: &found, misses: &misses)
                if next == nil, found, Self.systemSelection() != nil {
                    showTask?.cancel()
                    bubble.hide()
                    shown = nil
                }
                guard let next,
                      next.app.processIdentifier != shown?.pid || next.anchor != shown?.anchor else { continue }
                shown = (next.app.processIdentifier, next.anchor)
                showTask?.cancel()
                showTask = Task { // apart: thumbnails take a while and must not stall the polling
                    guard !Task.isCancelled, active else { return }
                    await bubble.show(next.app, anchor: next.anchor, edge: .bottom)
                }
            }
        }
    }

    private func target(found: inout Bool, misses: inout Int) -> (app: NSRunningApplication, anchor: CGRect)? {
        if let (title, frame) = Self.systemSelection() {
            found = true
            // The switcher may use the Finder name ("Visual Studio Code") rather than the app's own ("Code").
            guard let app = order.first(where: { app in
                app.localizedName == title
                    || app.bundleURL.map { FileManager.default.displayName(atPath: $0.path).hasPrefix(title) } == true
            }) else { return nil }
            let bottomLeft = AX.appKitPoint(CGPoint(x: frame.minX, y: frame.maxY))
            return (app, CGRect(origin: bottomLeft, size: frame.size))
        }
        // Fallback: our own tracking; the system switcher sits in the middle of the main screen.
        // Not before it had time to appear, or the bubble starts in the wrong place.
        misses += 1
        guard !found, misses >= Self.patience, order.indices.contains(index), let screen = NSScreen.main else { return nil }
        return (order[index], CGRect(x: screen.frame.midX, y: screen.frame.midY - 70, width: 0, height: 140))
    }

    private func end() {
        active = false
        updateTask?.cancel()
        bubble.hide()
        bubble.flush()
    }

    /// Regular apps as the system switcher lists them: most recently used first.
    private func appOrder() -> [NSRunningApplication] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let known = recent + Self.zOrderPIDs().filter { !recent.contains($0) }
        let rank = Dictionary(known.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return apps.sorted { (rank[$0.processIdentifier] ?? .max) < (rank[$1.processIdentifier] ?? .max) }
    }

    /// Owners of on-screen windows, front to back: the best guess of recent-use order for apps
    /// activated before we started.
    private static func zOrderPIDs() -> [pid_t] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var seen = Set<pid_t>(), result: [pid_t] = []
        for window in info where (window[kCGWindowLayer as String] as? Int) == 0 {
            if let pid = window[kCGWindowOwnerPID as String] as? pid_t, seen.insert(pid).inserted { result.append(pid) }
        }
        return result
    }

    /// Selected item of the system ⌘Tab switcher, read from the Dock's accessibility tree.
    private static func systemSelection() -> (String, CGRect)? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let children: [AXUIElement] = AX.value(AXUIElementCreateApplication(dock.processIdentifier), kAXChildrenAttribute) ?? []
        let lists = children.filter { AX.value($0, kAXRoleAttribute) as String? == kAXListRole }
        // The Dock's own icon list is always there; the switcher list exists only while ⌘Tab is open.
        let switcher = lists.first { (AX.value($0, kAXSubroleAttribute) as String?)?.contains("ProcessSwitcher") == true }
            ?? (lists.count > 1 ? lists.last : nil)
        #if DEBUG
        log.debug("⌘Tab AX: \(lists.count) lists, subroles \(lists.map { AX.value($0, kAXSubroleAttribute) as String? ?? "-" })")
        #endif
        guard let switcher else { return nil }
        let items: [AXUIElement] = AX.value(switcher, kAXChildrenAttribute) ?? []
        let selected = (AX.value(switcher, kAXSelectedChildrenAttribute) as [AXUIElement]?)?.first
            ?? items.first { AX.value($0, kAXSelectedAttribute) as Bool? == true }
        guard let selected, let title: String = AX.value(selected, kAXTitleAttribute), let frame = AX.frame(selected) else { return nil }
        return (title, frame)
    }
}
