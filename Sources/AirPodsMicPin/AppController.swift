import AppKit
import CoreAudio
import MicPinCore
import ServiceManagement

/// Identifies a priority-list entry for menu actions.
private final class ListRef: NSObject {
    let direction: Direction
    let uid: String
    init(_ direction: Direction, _ uid: String) {
        self.direction = direction
        self.uid = uid
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let legacyForcedUIDKey = "ForcedInputUID"
    private static let pausedKey = "Paused"
    private static let namesKey = "DeviceNames"
    private static let volumesKey = "Volumes"
    private static func listKey(_ d: Direction) -> String { d == .input ? "InputPriority" : "OutputPriority" }

    private let defaults = UserDefaults.standard
    private var policies: [Direction: PinPolicy] = [
        .input: PinPolicy(direction: .input),
        .output: PinPolicy(direction: .output),
    ]
    /// Last-seen names by UID, so disconnected list entries show a name, not a UID.
    private var names: [String: String] = [:]
    private var paused = false
    private var devices: [AudioDevice] = []
    private var statusItem: NSStatusItem!
    private var listeners: [CoreAudioSystem.ListenerToken] = []
    private var pendingReconcile: DispatchWorkItem?
    private var lastStatus: [Direction: PinStatus] = [:]
    private var volumes = VolumeMemory()
    /// Volume listeners by "direction:id:uid", re-synced whenever the device list changes.
    private var volumeListeners: [String: CoreAudioSystem.ListenerToken] = [:]
    /// The default device per direction at the last reconcile, to spot changes.
    private var lastDefaultUID: [Direction: String] = [:]

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = Bundle.main.infoDictionary
        Log.app.info("launching \(Log.subsystem, privacy: .public) \(info?["CFBundleShortVersionString"] as? String ?? "dev", privacy: .public)")

        loadSettings()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.toolTip = "AirPods Mic Pin"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // Listener blocks run on the main queue, so the handlers are on the main actor.
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
                         kAudioHardwarePropertyDevices] {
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
                self?.resetLimiters()
                self?.scheduleReconcile(reason: "wake", delay: 2)
            }
        }

        reconcile(reason: "launch")
    }

    private func loadSettings() {
        // 1.0 stored a single forced input; it becomes the head of the input list.
        if defaults.object(forKey: Self.listKey(.input)) == nil,
           let old = defaults.string(forKey: Self.legacyForcedUIDKey), !old.isEmpty {
            defaults.set([old], forKey: Self.listKey(.input))
            Log.app.notice("migrated forced input \(old, privacy: .public) to the input priority list")
        }
        defaults.removeObject(forKey: Self.legacyForcedUIDKey)

        paused = defaults.bool(forKey: Self.pausedKey)
        names = defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        let saved = defaults.dictionary(forKey: Self.volumesKey) ?? [:]
        volumes = VolumeMemory(saved: saved.compactMapValues { ($0 as? NSNumber)?.floatValue })
        for d in Direction.allCases {
            policies[d]!.paused = paused
            policies[d]!.chain = defaults.stringArray(forKey: Self.listKey(d)) ?? []
            Log.app.info("\(d.rawValue, privacy: .public) priority: \(self.policies[d]!.chain.joined(separator: " > "), privacy: .public)")
        }
    }

    private func setChain(_ chain: [String], for d: Direction) {
        policies[d]!.chain = chain
        policies[d]!.limiter.reset()
        defaults.set(chain, forKey: Self.listKey(d))
        Log.app.notice("\(d.rawValue, privacy: .public) priority set: \(chain.map(self.name).joined(separator: " > "), privacy: .public)")
        reconcile(reason: "\(d.rawValue) list edited")
    }

    private func resetLimiters() {
        for d in Direction.allCases { policies[d]!.limiter.reset() }
    }

    private func name(_ uid: String) -> String {
        devices.first { $0.uid == uid }?.name ?? names[uid] ?? uid
    }

    /// Remember names of listed devices while they're connected.
    private func rememberNames() {
        let listed = Set(policies.values.flatMap(\.chain))
        var changed = false
        for d in devices where listed.contains(d.uid) && names[d.uid] != d.name {
            names[d.uid] = d.name
            changed = true
        }
        if changed { defaults.set(names, forKey: Self.namesKey) }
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
        rememberNames()
        syncVolumeListeners()

        var cooldownNeeded = false
        for d in Direction.allCases {
            let defaultID = CoreAudioSystem.defaultID(d)
            let current = devices.first { $0.id == defaultID }
            Log.audio.info("reconcile (\(reason, privacy: .public)): default \(d.rawValue, privacy: .public) = \(current?.name ?? "none", privacy: .public) [\(defaultID ?? 0)]")

            switch policies[d]!.decide(defaultID: defaultID, devices: devices, now: now) {
            case .nothing:
                break
            case .setDefault(let to, let from):
                if d == .input, let from, from.transport.isBluetooth, CoreAudioSystem.isRunningSomewhere(from.id) {
                    Log.audio.notice("\(from.name, privacy: .public) is in use by some process (call app?); forcing default input anyway. That app keeps its own handle and may hold the headset in HFP.")
                }
                let status = CoreAudioSystem.setDefault(d, to.id)
                if status == noErr {
                    Log.audio.notice("forced default \(d.rawValue, privacy: .public): \(from?.name ?? "none", privacy: .public) -> \(to.name, privacy: .public)")
                } else {
                    Log.audio.error("setting default \(d.rawValue, privacy: .public) to \(to.name, privacy: .public) failed: OSStatus \(status)")
                }
            }

            noteDefault(d)

            let status = policies[d]!.status(devices: devices, now: now)
            if status != lastStatus[d] {
                logStatus(status, d)
                lastStatus[d] = status
                if case .backingOff = status { cooldownNeeded = true }
            }
        }
        if cooldownNeeded {
            // Re-check once the cooldown ends.
            scheduleReconcile(reason: "cooldown", delay: ForceLimiter().cooldown + 0.5)
        }
        updateIcon()
    }

    // MARK: Volume memory

    /// Called after each direction is reconciled: if the default device changed
    /// (by us, by macOS on connect, or by the user), give it back its last volume.
    private func noteDefault(_ d: Direction) {
        guard let id = CoreAudioSystem.defaultID(d), let dev = devices.first(where: { $0.id == id }) else {
            lastDefaultUID[d] = nil
            return
        }
        guard lastDefaultUID[d] != dev.uid else { return }
        lastDefaultUID[d] = dev.uid
        volumes.defaultChanged(d, now: now)
        restoreVolume(dev, d)
    }

    private func restoreVolume(_ dev: AudioDevice, _ d: Direction) {
        guard let target = volumes.volume(uid: dev.uid, direction: d),
              CoreAudioSystem.hasSettableVolume(dev.id, d) else { return }
        let current = CoreAudioSystem.volume(dev.id, d)
        if let current, abs(current - target) < 0.005 { return }
        let status = CoreAudioSystem.setVolume(dev.id, d, target)
        if status == noErr {
            Log.audio.notice("restored \(d.rawValue, privacy: .public) volume of \(dev.name, privacy: .public): \(Self.percent(current), privacy: .public) -> \(Self.percent(target), privacy: .public)")
        } else {
            Log.audio.error("restoring \(d.rawValue, privacy: .public) volume of \(dev.name, privacy: .public) failed: OSStatus \(status)")
        }
        // A device that just connected can ignore or override the first set
        // (Bluetooth especially); check again once it has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.lastDefaultUID[d] == dev.uid,
                      let now = CoreAudioSystem.volume(dev.id, d), abs(now - target) >= 0.005 else { return }
                CoreAudioSystem.setVolume(dev.id, d, target)
                self.volumes.defaultChanged(d, now: self.now) // keep ignoring the echo
                Log.audio.notice("re-applied \(d.rawValue, privacy: .public) volume of \(dev.name, privacy: .public): \(Self.percent(now), privacy: .public) -> \(Self.percent(target), privacy: .public)")
            }
        }
    }

    /// One volume listener per (device, direction) that has a settable volume.
    private func syncVolumeListeners() {
        var wanted: [String: (AudioDevice, Direction)] = [:]
        for d in Direction.allCases {
            for dev in devices where dev.supports(d) && CoreAudioSystem.hasSettableVolume(dev.id, d) {
                wanted["\(d.rawValue):\(dev.id):\(dev.uid)"] = (dev, d)
            }
        }
        for key in volumeListeners.keys where wanted[key] == nil {
            volumeListeners[key] = nil
        }
        for (key, (dev, d)) in wanted where volumeListeners[key] == nil {
            let id = dev.id
            volumeListeners[key] = CoreAudioSystem.listen(object: id, CoreAudioSystem.volumeAddress(d), queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.volumeChanged(id, d) }
            }
        }
    }

    private func volumeChanged(_ id: AudioObjectID, _ d: Direction) {
        guard let dev = devices.first(where: { $0.id == id }), let v = CoreAudioSystem.volume(id, d) else { return }
        let isDefault = CoreAudioSystem.defaultID(d) == id
        if volumes.observe(uid: dev.uid, direction: d, volume: v, isDefault: isDefault, now: now) {
            defaults.set(volumes.saved, forKey: Self.volumesKey)
            Log.audio.info("\(d.rawValue, privacy: .public) volume of \(dev.name, privacy: .public) is now \(Self.percent(v), privacy: .public); remembered")
        }
    }

    private static func percent(_ v: Float?) -> String {
        v.map { "\(Int(($0 * 100).rounded()))%" } ?? "?"
    }

    private func logDevices() {
        Log.audio.info("\(self.devices.count) audio devices")
        for d in Direction.allCases {
            for dev in DeviceSelection.devices(d, devices) {
                Log.audio.info("  \(d.rawValue, privacy: .public): \(dev.name, privacy: .public) uid=\(dev.uid, privacy: .public) id=\(dev.id) transport=\(String(describing: dev.transport), privacy: .public)")
            }
        }
    }

    private func logStatus(_ status: PinStatus, _ d: Direction) {
        let dir = d.rawValue
        switch status {
        case .paused: Log.app.notice("\(dir, privacy: .public) status: paused")
        case .notConfigured: Log.app.notice("\(dir, privacy: .public) status: not managed (empty priority list\(d == .input ? " and no built-in mic" : "", privacy: .public))")
        case .noneAvailable: Log.app.notice("\(dir, privacy: .public) status: nothing in the priority list is connected; doing nothing")
        case .forcing(let dev): Log.app.notice("\(dir, privacy: .public) status: forcing \(dev.name, privacy: .public)")
        case .backingOff(let dev): Log.app.error("\(dir, privacy: .public) status: something keeps switching away from \(dev.name, privacy: .public); backing off for \(ForceLimiter().cooldown) s")
        }
    }

    // MARK: UI

    private func status(_ d: Direction) -> PinStatus { policies[d]!.status(devices: devices, now: now) }

    private func needsAttention(_ d: Direction) -> Bool {
        switch status(d) {
        case .noneAvailable, .backingOff: true
        case .notConfigured: d == .input // output may be deliberately unmanaged
        case .paused, .forcing: false
        }
    }

    private func updateIcon() {
        let symbol: String
        if paused {
            symbol = "pause.circle"
        } else if Direction.allCases.contains(where: needsAttention) {
            symbol = "exclamationmark.triangle"
        } else {
            symbol = "airpods"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "AirPods Mic Pin")
            ?? NSImage(systemSymbolName: "mic", accessibilityDescription: "AirPods Mic Pin")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func statusText(_ d: Direction) -> String {
        let label = d.label
        switch status(d) {
        case .paused: return "\(label): paused"
        case .notConfigured: return d == .input ? "\(label): no built-in mic, add one below" : "\(label): not managed"
        case .noneAvailable: return "\(label): nothing in the list is connected"
        case .forcing(let dev):
            let vol = CoreAudioSystem.hasSettableVolume(dev.id, d) ? "  (volume \(Self.percent(CoreAudioSystem.volume(dev.id, d))))" : ""
            return "\(label): \(dev.name)\(vol)"
        case .backingOff(let dev): return "\(label): backing off (keeps changing from \(dev.name))"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        devices = CoreAudioSystem.devices()
        menu.removeAllItems()

        for d in Direction.allCases { menu.addItem(disabled(statusText(d))) }
        menu.addItem(.separator())

        let pause = item("Pause", #selector(togglePause))
        pause.state = paused ? .on : .off
        menu.addItem(pause)

        for d in Direction.allCases {
            menu.addItem(.separator())
            addPrioritySection(d, to: menu)
        }
        menu.addItem(.separator())

        let login = item("Launch at login", #selector(toggleLaunchAtLogin))
        let loginStatus = SMAppService.mainApp.status
        login.state = loginStatus == .enabled ? .on : .off
        menu.addItem(login)
        switch loginStatus {
        case .requiresApproval:
            menu.addItem(item("  Needs approval in Login Items settings...", #selector(openLoginItems)))
        case .notFound where Bundle.main.bundleURL.pathExtension != "app":
            // macOS also reports .notFound for a bundled app that has simply never
            // been registered, so only warn when we really aren't running from one.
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

    /// "Input priority:" followed by the numbered list (each with a Move/Remove
    /// submenu; the one in use is checked) and an "Add" submenu.
    private func addPrioritySection(_ d: Direction, to menu: NSMenu) {
        menu.addItem(disabled("\(d.label) priority (first connected wins):"))
        let policy = policies[d]!
        let target = DeviceSelection.target(chain: policy.effectiveChain(devices: devices), direction: d, devices: devices)

        if policy.chain.isEmpty {
            let text: String
            if d == .input, let mic = DeviceSelection.builtInMic(devices) {
                text = "\(mic.name) (built-in default)"
            } else {
                text = d == .input ? "(empty)" : "(empty: macOS chooses)"
            }
            let i = disabled(text)
            i.indentationLevel = 1
            i.state = target != nil ? .on : .off
            menu.addItem(i)
        }

        for (n, uid) in policy.chain.enumerated() {
            let connected = DeviceSelection.device(uid: uid, direction: d, in: devices) != nil
            let i = NSMenuItem(title: "\(n + 1). \(name(uid))\(connected ? "" : "  (not connected)")",
                               action: nil, keyEquivalent: "")
            i.indentationLevel = 1
            i.state = target?.uid == uid ? .on : .off
            let sub = NSMenu()
            let ref = ListRef(d, uid)
            let up = item("Move Up", #selector(moveUp(_:)))
            up.representedObject = ref
            up.isEnabled = n > 0
            let down = item("Move Down", #selector(moveDown(_:)))
            down.representedObject = ref
            down.isEnabled = n < policy.chain.count - 1
            let remove = item("Remove", #selector(removeFromList(_:)))
            remove.representedObject = ref
            sub.autoenablesItems = false
            [up, down, .separator(), remove].forEach(sub.addItem)
            i.submenu = sub
            menu.addItem(i)
        }

        let add = NSMenuItem(title: "Add \(d.rawValue) device", action: nil, keyEquivalent: "")
        add.indentationLevel = 1
        let sub = NSMenu()
        let candidates = DeviceSelection.devices(d, devices).filter { !policy.chain.contains($0.uid) }
        for dev in candidates {
            let i = item(dev.name, #selector(addToList(_:)))
            i.representedObject = ListRef(d, dev.uid)
            sub.addItem(i)
        }
        if candidates.isEmpty { sub.addItem(disabled("(every connected device is listed)")) }
        add.submenu = sub
        menu.addItem(add)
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
        paused.toggle()
        defaults.set(paused, forKey: Self.pausedKey)
        for d in Direction.allCases { policies[d]!.paused = paused }
        resetLimiters()
        Log.app.notice("\(self.paused ? "paused" : "resumed", privacy: .public) by user")
        reconcile(reason: "pause toggled")
    }

    @objc private func addToList(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? ListRef else { return }
        names[ref.uid] = sender.title
        defaults.set(names, forKey: Self.namesKey)
        setChain(PriorityList.adding(ref.uid, to: policies[ref.direction]!.chain), for: ref.direction)
    }

    @objc private func removeFromList(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? ListRef else { return }
        setChain(PriorityList.removing(ref.uid, from: policies[ref.direction]!.chain), for: ref.direction)
    }

    @objc private func moveUp(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? ListRef else { return }
        setChain(PriorityList.moving(ref.uid, by: -1, in: policies[ref.direction]!.chain), for: ref.direction)
    }

    @objc private func moveDown(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? ListRef else { return }
        setChain(PriorityList.moving(ref.uid, by: 1, in: policies[ref.direction]!.chain), for: ref.direction)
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
                "Keeps Bluetooth headsets out of the low-quality hands-free profile by pinning the default input, "
                + "keeps the default output on the first available device in your list, "
                + "and restores each device's last volume."),
        ])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
