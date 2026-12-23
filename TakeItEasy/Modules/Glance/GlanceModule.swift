import SwiftUI

/// Window previews, three ways, each with its own switch:
/// hovering a Dock icon, inside the system ⌘Tab, and ⌥` between the windows of the front app.
final class GlanceModule: TIEModule {
    let id = "glance"
    let name = String(localized: "Glance")
    let summary = String(localized: "Anteprime delle finestre nel Dock, nel ⌘Tab e con ⌥`.")
    let symbol = "macwindow.on.rectangle"
    let requiredPermissions: [TIEPermission] = [.accessibility, .screenRecording]

    static let dockKey = "glance.dock", commandTabKey = "glance.commandTab", switcherKey = "glance.switcher"

    private let dock = DockPreview()
    private let commandTab = CommandTabPreview()
    private let switcher = WindowSwitcher()
    private lazy var tap = EventTap(events: [.keyDown, .flagsChanged]) { [weak self] in self?.handle($0) ?? false }
    private var running = false

    init() { Self.migrateSwitch() }

    func start() throws {
        running = true
        try apply()
    }

    func stop() {
        running = false
        try? apply()
    }

    func settingsView() -> AnyView {
        AnyView(GlanceSettingsView { [weak self] in try? self?.apply() })
    }

    private static func isOn(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    /// Starts and stops the three parts to match the module's state and the user's switches.
    private func apply() throws {
        if running, Self.isOn(Self.dockKey) { dock.start() } else { dock.stop() }
        let commandTabOn = running && Self.isOn(Self.commandTabKey)
        let switcherOn = running && Self.isOn(Self.switcherKey)
        if commandTabOn { commandTab.start() } else { commandTab.stop() }
        if !switcherOn { switcher.cancel() }
        if commandTabOn || switcherOn { try tap.start() } else { tap.stop() }
    }

    private func handle(_ event: TapEvent) -> Bool {
        // Only the arrows used inside the ⌘Tab bubble are swallowed: the system switcher keeps working.
        if Self.isOn(Self.commandTabKey), commandTab.observe(event) { return true }
        return Self.isOn(Self.switcherKey) && switcher.handle(event)
    }

    /// Switch used to be a module of its own: keep whatever the user had turned on. Runs once.
    private static func migrateSwitch() {
        let defaults = UserDefaults.standard
        var enabled = defaults.stringArray(forKey: "enabledModules") ?? []
        guard enabled.contains("switch") else { return }
        if !enabled.contains("glance") {
            enabled.append("glance")
            defaults.set(false, forKey: dockKey)
        }
        enabled.removeAll { $0 == "switch" }
        defaults.set(enabled, forKey: "enabledModules")
    }
}

private struct GlanceSettingsView: View {
    let apply: () -> Void
    @AppStorage(GlanceModule.dockKey) private var dock = true
    @AppStorage(GlanceModule.commandTabKey) private var commandTab = true
    @AppStorage(GlanceModule.switcherKey) private var switcher = true

    var body: some View {
        Toggle("Anteprime nel Dock", isOn: $dock).onChange(of: dock) { apply() }
        hint("Passa sopra un'icona del Dock: clic su una miniatura per portarla in primo piano, clic centrale per chiuderla, digita per filtrare.")
        Toggle("Anteprime nel ⌘Tab", isOn: $commandTab).onChange(of: commandTab) { apply() }
        hint("Tieni premuto ⌘ come sempre: ↑ per entrare nelle finestre, ← → per scorrerle, rilascia ⌘ per aprire.")
        Toggle("Finestre della stessa app con ⌥`", isOn: $switcher).onChange(of: switcher) { apply() }
        hint("Tieni premuto ⌥ e premi ` per scorrere le finestre dell'app in primo piano; rilascia ⌥ per scegliere.")
    }

    private func hint(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
