import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var items: [String: NSStatusItem] = [:]
    private var timer: Timer?
    private let monitor = DeviceMonitor()
    private var eventRefresh: DispatchWorkItem?
    private var rescanQueued = false
    private var scanning = false
    private var lastScan = ScanResult()
    private var checkedAt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "nl.local.Logibat").count <= 1 else {
            NSApp.terminate(nil); return
        }
        // macOS places newly inserted status items to the left of earlier ones.
        for kind in ["mouse", "keyboard"] {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            items[kind] = item
            item.button?.image = deviceIcon(kind)
            item.button?.imagePosition = .imageLeading
            item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            item.button?.title = " —"
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
        }
        refresh()
        monitor.onChange = { [weak self] in self?.deviceChanged() }
        monitor.onListeningChange = { [weak self] in self?.scheduleTimer() }
        scheduleTimer()
        monitor.start()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// With live events, polling is only a safety net; without them, poll as before.
    private var pollInterval: TimeInterval { monitor.listening ? 600 : 120 }

    private func scheduleTimer() {
        guard timer?.timeInterval != pollInterval else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = pollInterval / 8
    }

    /// Events arrive in bursts and the first battery value after a reconnect can be stale,
    /// so wait for things to settle and scan once.
    private func deviceChanged() {
        guard eventRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.eventRefresh = nil
            self?.refresh()
        }
        eventRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    @objc private func wokeUp() {
        monitor.rearm()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh() }
    }

    @objc private func refresh() {
        // A change during a scan may not be in its result; scan again afterwards.
        guard !scanning else { rescanQueued = true; return }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let result = scanBatteries()
            DispatchQueue.main.async {
                if CommandLine.arguments.contains("--trace") {
                    print("scan:", result.readings.map { "\($0.name) \($0.percent)%\($0.charging ? " charging" : "")" }, "interval:", Int(self.pollInterval))
                }
                self.lastScan = result
                self.checkedAt = Date()
                self.scanning = false
                self.render()
                if self.rescanQueued {
                    self.rescanQueued = false
                    self.refresh()
                }
            }
        }
    }

    private func render() {
        for (kind, item) in items {
            let reading = lastScan.readings.filter { $0.kind == kind }.min { $0.percent < $1.percent }
            let value = reading.map { "\($0.approximate ? "≈" : "")\($0.percent)%\($0.charging ? "ϟ" : "")" } ?? "—"
            item.button?.title = " " + value
            item.button?.contentTintColor = (reading?.percent ?? 100) <= 15 ? .systemOrange : nil
            item.button?.toolTip = reading.map { "\($0.name): \(value)" } ?? "\(kind == "keyboard" ? "Keyboard" : "Mouse"): no battery data"
            item.button?.setAccessibilityLabel(item.button?.toolTip)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = NSMenuItem(title: "Logibat", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        if lastScan.readings.isEmpty {
            menu.addItem(withTitle: lastScan.permissionDenied ? "Logitech access required" : "No active MX devices found", action: nil, keyEquivalent: "")
            menu.addItem(withTitle: "Wake your mouse and keyboard, then refresh.", action: nil, keyEquivalent: "")
        }
        for reading in lastScan.readings {
            let label = "\(reading.name) · \(reading.approximate ? "≈" : "")\(reading.percent)%\(reading.charging ? " · charging" : "")"
            let row = NSMenuItem(title: label, action: nil, keyEquivalent: "")
            row.image = deviceIcon(reading.kind)
            row.submenu = detailsMenu(reading)
            menu.addItem(row)
        }
        if let date = checkedAt {
            menu.addItem(withTitle: "Checked at \(date.formatted(date: .omitted, time: .shortened)) · \(monitor.listening ? "live updates" : "every 2 minutes")", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        let refreshItem = menu.addItem(withTitle: scanning ? "Reading batteries…" : "Refresh now", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.isEnabled = !scanning
        let permission = menu.addItem(withTitle: "Configure access…", action: #selector(openPermissions), keyEquivalent: "")
        permission.target = self
        let login = menu.addItem(withTitle: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Logibat", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
    }

    /// One line per detail, kept out of the main menu so it stays narrow.
    /// Unified Battery extras are undocumented, so any non-zero value is shown as "yes" with the raw byte.
    private func detailsMenu(_ reading: BatteryReading) -> NSMenu {
        let fields = [("External power", reading.externalPower),
                      ("Fast charging", reading.fastCharging),
                      ("Removable battery", reading.removableBattery)]
        let lines = ["Battery: \(reading.approximate ? "≈" : "")\(reading.percent)%",
                     "Charging: \(reading.charging ? "yes" : "no")"]
            + fields.compactMap { label, value in
                value.map { "\(label): \($0 == 0 ? "no" : String(format: "yes (0x%02X)", $0))" }
            }
        let menu = NSMenu()
        // Informational rows: enabled so they render in normal text instead of greyed out.
        menu.autoenablesItems = false
        for line in lines { menu.addItem(withTitle: line, action: nil, keyEquivalent: "") }
        return menu
    }

    @objc private func openPermissions() {
        let alert = NSAlert()
        alert.messageText = "Allow Logibat to access your Logitech devices"
        alert.informativeText = "Add Logibat.app under System Settings → Privacy & Security → Input Monitoring and enable it. Then quit and reopen Logibat.\n\nLogibat only reads Logitech battery data through the vendor interface; it does not record keystrokes."
        alert.addButton(withTitle: "Open settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change launch at login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

// Trace output is often piped to a file; flush each line so nothing is lost on exit.
if CommandLine.arguments.contains("--trace") { setvbuf(stdout, nil, _IOLBF, 0) }

if CommandLine.arguments.contains("--diagnose") {
    let result = scanBatteries()
    print("Interfaces: \(result.interfaces), permission required: \(result.permissionDenied)")
    let data = try JSONEncoder().encode(result.readings)
    print(String(data: data, encoding: .utf8)!)
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
