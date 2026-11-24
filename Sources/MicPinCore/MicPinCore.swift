// Pure device-selection logic. Nothing here talks to CoreAudio or AppKit, so
// it can be unit-tested with `swift test`.

/// How a device is attached. Mirrors the kAudioDeviceTransportType* constants
/// the app cares about; the glue layer maps the raw FourCC values.
public enum Transport: Equatable, Sendable {
    case builtIn
    case bluetooth
    case bluetoothLE
    case usb
    case virtual
    case aggregate
    case other(UInt32)

    public var isBluetooth: Bool { self == .bluetooth || self == .bluetoothLE }
}

/// A snapshot of one audio device, as the glue layer read it.
public struct AudioDevice: Equatable, Sendable {
    /// The CoreAudio AudioObjectID. Only valid for this snapshot: it can change
    /// across reconnects and reboots, so it is never persisted.
    public var id: UInt32
    /// kAudioDevicePropertyDeviceUID: stable, and what we persist.
    public var uid: String
    public var name: String
    public var transport: Transport
    public var hasInput: Bool

    public init(id: UInt32, uid: String, name: String, transport: Transport, hasInput: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transport = transport
        self.hasInput = hasInput
    }
}

public enum DeviceSelection {
    /// Input-capable devices, sorted for display (built-in first, then by name).
    public static func inputDevices(_ devices: [AudioDevice]) -> [AudioDevice] {
        devices.filter(\.hasInput).sorted { a, b in
            let ab = a.transport == .builtIn, bb = b.transport == .builtIn
            if ab != bb { return ab }
            return a.name.lowercased() < b.name.lowercased()
        }
    }

    /// The built-in microphone, found by transport type rather than by name
    /// ("MacBook Pro Microphone" has no "built" in it).
    public static func builtInMic(_ devices: [AudioDevice]) -> AudioDevice? {
        inputDevices(devices).first { $0.transport == .builtIn }
    }

    /// The UID to force: the stored choice if there is one, else the built-in
    /// mic's UID. A stored UID is kept even while that device is absent, so a
    /// reconnecting device is picked up again.
    public static func forcedUID(stored: String?, devices: [AudioDevice]) -> String? {
        if let stored, !stored.isEmpty { return stored }
        return builtInMic(devices)?.uid
    }

    public static func device(uid: String?, in devices: [AudioDevice]) -> AudioDevice? {
        guard let uid else { return nil }
        return devices.first { $0.uid == uid && $0.hasInput }
    }
}

/// What the app should show and do.
public enum PinStatus: Equatable, Sendable {
    case paused
    case noForcedDevice                 // nothing chosen and no built-in mic
    case forcedDeviceMissing(uid: String)
    case forcing(AudioDevice)
    case backingOff(AudioDevice)        // loop guard tripped
}

public enum Decision: Equatable, Sendable {
    case nothing
    case setDefaultInput(to: AudioDevice, from: AudioDevice?)
}

/// Guards against fighting another agent (or macOS itself) that keeps
/// switching the default input back: at most `maxForces` corrections within
/// `window` seconds, then stand down for `cooldown` seconds.
public struct ForceLimiter: Equatable, Sendable {
    public var maxForces: Int
    public var window: Double
    public var cooldown: Double
    public private(set) var recent: [Double] = []
    public private(set) var coolingUntil: Double?

    public init(maxForces: Int = 5, window: Double = 10, cooldown: Double = 30) {
        self.maxForces = maxForces
        self.window = window
        self.cooldown = cooldown
    }

    public func isCoolingDown(now: Double) -> Bool {
        if let until = coolingUntil { return now < until }
        return false
    }

    /// Returns true if a force is allowed now, and records it.
    public mutating func allow(now: Double) -> Bool {
        if let until = coolingUntil {
            if now < until { return false }
            coolingUntil = nil
            recent.removeAll()
        }
        recent.removeAll { now - $0 > window }
        if recent.count >= maxForces {
            coolingUntil = now + cooldown
            return false
        }
        recent.append(now)
        return true
    }

    public mutating func reset() {
        recent.removeAll()
        coolingUntil = nil
    }
}

public struct PinPolicy: Sendable {
    public var paused = false
    public var storedUID: String?
    public var limiter = ForceLimiter()

    public init(paused: Bool = false, storedUID: String? = nil, limiter: ForceLimiter = ForceLimiter()) {
        self.paused = paused
        self.storedUID = storedUID
        self.limiter = limiter
    }

    public func status(devices: [AudioDevice], now: Double) -> PinStatus {
        if paused { return .paused }
        guard let uid = DeviceSelection.forcedUID(stored: storedUID, devices: devices) else {
            return .noForcedDevice
        }
        guard let forced = DeviceSelection.device(uid: uid, in: devices) else {
            return .forcedDeviceMissing(uid: uid)
        }
        return limiter.isCoolingDown(now: now) ? .backingOff(forced) : .forcing(forced)
    }

    /// Decide whether to put the default input back. Records the force in the
    /// limiter when it decides to set it.
    public mutating func decide(defaultInputID: UInt32?, devices: [AudioDevice], now: Double) -> Decision {
        guard case .forcing(let forced) = status(devices: devices, now: now) else { return .nothing }
        if defaultInputID == forced.id { return .nothing }
        guard limiter.allow(now: now) else { return .nothing }
        let current = devices.first { $0.id == defaultInputID }
        return .setDefaultInput(to: forced, from: current)
    }
}
