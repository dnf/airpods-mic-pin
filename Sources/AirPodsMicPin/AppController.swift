import AppKit
import CoreAudio
import MicPinCore
import ServiceManagement

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let forcedUIDKey = "ForcedInputUID"
    private static let pausedKey = "Paused"

    private let defaults = UserDefaults.standard
    private var policy = PinPolicy()
    private var devices: [AudioDevice] = []
    private var statusItem: NSStatusItem!
    private var listeners: [CoreAudioSystem.ListenerToken] = []
    private var pendingReconcile: DispatchWorkItem?
    private var lastStatus: PinStatus?

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = Bundle.main.infoDictionary
        Log.app.info("launching \(Log.subsystem, privacy: .public) \(info?["CFBundleShortVersionString"] as? String ?? "dev", privacy: .public)")

        policy.storedUID = defaults.string(forKey: Self.forcedUIDKey)
        policy.paused = defaults.bool(forKey: Self.pausedKey)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.toolTip = "AirPods Mic Pin"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // Listener blocks run on the main queue, so the handlers are on the main actor.
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            let name = CoreAudioSystem.fourCC(selector)
            if let token = CoreAudioSystem.listen(selector, queue: .main, { [weak self] in
                MainActor.assumeIsolated {
                    Log.audio.debug("property changed: \(name, privacy: .public)")
                    self?.scheduleReconcile(reason: name, delay: 0.15)
                }
            }) {
                listeners.append(token)
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Log.app.info("system will sleep")
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Log.app.info("system woke; rechecking in 2 s")
                self?.policy.limiter.reset()
                self?.scheduleReconcile(reason: "wake", delay: 2)
            }
        }

        reconcile(reason: "launch")
    }

    // MARK: Core loop

    /// Coalesce bursts of CoreAudio notifications (a Bluetooth connect fires
    /// several) into one reconcile.
    private func scheduleReconcile(reason: String, delay: Double) {
        pendingReconcile?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reconcile(reason: reason) }
        }
        pendingReconcile = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reconcile(reason: String) {
        let previous = devices
        devices = CoreAudioSystem.devices()
        if previous.map(\.uid) != devices.map(\.uid) || reason == "launch" {
            logDevices()
        }

        let defaultID = CoreAudioSystem.defaultInputID()
        let current = devices.first { $0.id == defaultID }
        Log.audio.info("reconcile (\(reason, privacy: .public)): default input = \(current?.name ?? "none", privacy: .public) [\(defaultID ?? 0)]")

        switch policy.decide(defaultInputID: defaultID, devices: devices, now: now) {
        case .nothing:
            break
        case .setDefaultInput(let to, let from):
            if let from, from.transport.isBluetooth, CoreAudioSystem.isRunningSomewhere(from.id) {
                Log.audio.notice("\(from.name, privacy: .public) is in use by some process (call app?); forcing default input anyway. That app keeps its own handle and may hold the headset in HFP.")
            }
            let status = CoreAudioSystem.setDefaultInput(to.id)
            if status == noErr {
                Log.audio.notice("forced default input: \(from?.name ?? "none", privacy: .public) -> \(to.name, privacy: .public)")
            } else {
                Log.audio.error("setting default input to \(to.name, privacy: .public) failed: OSStatus \(status)")
            }
        }

        let status = policy.status(devices: devices, now: now)
        if status != lastStatus {
            logStatus(status)
            lastStatus = status
            if case .backingOff = status {
                // Re-check once the cooldown ends.
                scheduleReconcile(reason: "cooldown", delay: policy.limiter.cooldown + 0.5)
            }
        }
        updateIcon(status)
    }

    private func logDevices() {
        Log.audio.info("\(self.devices.count) audio devices, \(DeviceSelection.inputDevices(self.devices).count) inputs")
        for d in DeviceSelection.inputDevices(devices) {
            Log.audio.info("  input: \(d.name, privacy: .public) uid=\(d.uid, privacy: .public) id=\(d.id) transport=\(String(describing: d.transport), privacy: .public)")
        }
    }

    private func logStatus(_ status: PinStatus) {
        switch status {
        case .paused: Log.app.notice("status: paused")
        case .noForcedDevice: Log.app.notice("status: no forced device (no built-in mic and none chosen)")
        case .forcedDeviceMissing(let uid): Log.app.notice("status: forced device missing (\(uid, privacy: .public)); doing nothing")
        case .forcing(let d): Log.app.notice("status: forcing \(d.name, privacy: .public)")
        case .backingOff(let d): Log.app.error("status: something keeps switching the input away from \(d.name, privacy: .public); backing off for \(self.policy.limiter.cooldown) s")
        }
    }

    // MARK: UI

    private func updateIcon(_ status: PinStatus) {
        let symbol: String
        switch status {
        case .forcing: symbol = "airpods"
        case .paused: symbol = "pause.circle"
        case .noForcedDevice, .forcedDeviceMissing, .backingOff: symbol = "exclamationmark.triangle"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "AirPods Mic Pin")
            ?? NSImage(systemSymbolName: "mic", accessibilityDescription: "AirPods Mic Pin")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func statusText(_ status: PinStatus) -> String {
        switch status {
        case .paused: "Paused"
        case .noForcedDevice: "No built-in mic: pick a forced input below"
        case .forcedDeviceMissing(let uid): "Forced input missing: \(uid)"
        case .forcing(let d): "Forcing input: \(d.name)"
        case .backingOff(let d): "Backing off (input keeps changing from \(d.name))"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        devices = CoreAudioSystem.devices()
        menu.removeAllItems()

        let status = policy.status(devices: devices, now: now)
        menu.addItem(disabled(statusText(status)))
        menu.addItem(.separator())

        let pause = item("Pause", #selector(togglePause))
        pause.state = policy.paused ? .on : .off
        menu.addItem(pause)
        menu.addItem(.separator())

        menu.addItem(disabled("Forced input:"))
        let forced = DeviceSelection.forcedUID(stored: policy.storedUID, devices: devices)
        let inputs = DeviceSelection.inputDevices(devices)
        for d in inputs {
            let i = item(d.name, #selector(selectDevice(_:)))
            i.representedObject = d.uid
            i.state = d.uid == forced ? .on : .off
            i.indentationLevel = 1
            menu.addItem(i)
        }
        if let forced, !inputs.contains(where: { $0.uid == forced }) {
            let i = disabled("\(forced) (not connected)")
            i.state = .on
            i.indentationLevel = 1
            menu.addItem(i)
        }
        if policy.storedUID != nil, let builtIn = DeviceSelection.builtInMic(devices), builtIn.uid != forced {
            let reset = item("Reset to built-in mic", #selector(resetForced))
            reset.indentationLevel = 1
            menu.addItem(reset)
        }
        menu.addItem(.separator())

        let login = item("Launch at login", #selector(toggleLaunchAtLogin))
        let loginStatus = SMAppService.mainApp.status
        login.state = loginStatus == .enabled ? .on : .off
        menu.addItem(login)
        switch loginStatus {
        case .requiresApproval:
            menu.addItem(item("  Needs approval in Login Items settings...", #selector(openLoginItems)))
        case .notFound:
            menu.addItem(disabled("  (login item not available; run from the .app bundle)"))
        default: break
        }
        menu.addItem(.separator())

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        menu.addItem(item("About AirPods Mic Pin \(version) (\(build))", #selector(about)))
        menu.addItem(item("Quit", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    // MARK: Actions

    @objc private func togglePause() {
        policy.paused.toggle()
        defaults.set(policy.paused, forKey: Self.pausedKey)
        policy.limiter.reset()
        Log.app.notice("\(self.policy.paused ? "paused" : "resumed", privacy: .public) by user")
        reconcile(reason: "pause toggled")
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        policy.storedUID = uid
        defaults.set(uid, forKey: Self.forcedUIDKey)
        policy.limiter.reset()
        Log.app.notice("forced input set by user: \(sender.title, privacy: .public) uid=\(uid, privacy: .public)")
        reconcile(reason: "device selected")
    }

    @objc private func resetForced() {
        policy.storedUID = nil
        defaults.removeObject(forKey: Self.forcedUIDKey)
        policy.limiter.reset()
        Log.app.notice("forced input reset to built-in mic")
        reconcile(reason: "reset")
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
            Log.app.notice("launch at login: \(String(describing: service.status), privacy: .public)")
        } catch {
            Log.app.error("launch at login change failed: \(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at login"
            alert.informativeText = error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
    }

    @objc private func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func about() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string:
                "Keeps Bluetooth headsets out of the low-quality hands-free profile by pinning the default input.\n"
                + "Inspired by AirPods Sound Quality Fixer by milgra."),
        ])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
