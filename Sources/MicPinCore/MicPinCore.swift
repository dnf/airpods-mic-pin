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

/// Which system default a priority list controls.
public enum Direction: String, CaseIterable, Sendable {
    case input
    case output

    public var label: String { self == .input ? "Input" : "Output" }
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
    /// Has input streams and can be the default input.
    public var hasInput: Bool
    /// Has output streams and can be the default output.
    public var hasOutput: Bool

    public init(id: UInt32, uid: String, name: String, transport: Transport,
                hasInput: Bool, hasOutput: Bool = false) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transport = transport
        self.hasInput = hasInput
        self.hasOutput = hasOutput
    }

    public func supports(_ direction: Direction) -> Bool {
        direction == .input ? hasInput : hasOutput
    }
}

public enum DeviceSelection {
    /// Devices usable in `direction`, sorted for display (built-in first, then by name).
    public static func devices(_ direction: Direction, _ devices: [AudioDevice]) -> [AudioDevice] {
        devices.filter { $0.supports(direction) }.sorted { a, b in
            let ab = a.transport == .builtIn, bb = b.transport == .builtIn
            if ab != bb { return ab }
            return a.name.lowercased() < b.name.lowercased()
        }
    }

    public static func inputDevices(_ devices: [AudioDevice]) -> [AudioDevice] {
        self.devices(.input, devices)
    }

    /// The built-in microphone, found by transport type rather than by name
    /// ("MacBook Pro Microphone" has no "built" in it).
    public static func builtInMic(_ devices: [AudioDevice]) -> AudioDevice? {
        inputDevices(devices).first { $0.transport == .builtIn }
    }

    /// The priority list in effect. A stored list is used as is, including
    /// entries that are absent right now, so a reconnecting device is picked up
    /// again. With nothing stored, input falls back to the built-in mic and
    /// output is left alone.
    public static func effectiveChain(_ stored: [String], direction: Direction,
                                      devices: [AudioDevice]) -> [String] {
        let chain = stored.filter { !$0.isEmpty }
        if !chain.isEmpty || direction == .output { return chain }
        return builtInMic(devices).map { [$0.uid] } ?? []
    }

    public static func device(uid: String?, direction: Direction = .input,
                              in devices: [AudioDevice]) -> AudioDevice? {
        guard let uid else { return nil }
        return devices.first { $0.uid == uid && $0.supports(direction) }
    }

    /// The waterfall: the first entry in `chain` that is connected and usable
    /// in `direction`.
    public static func target(chain: [String], direction: Direction,
                              devices: [AudioDevice]) -> AudioDevice? {
        for uid in chain {
            if let d = device(uid: uid, direction: direction, in: devices) { return d }
        }
        return nil
    }
}

/// Editing operations on a priority list. Return a new list; never duplicate.
public enum PriorityList {
    public static func adding(_ uid: String, to list: [String]) -> [String] {
        list.contains(uid) ? list : list + [uid]
    }

    public static func removing(_ uid: String, from list: [String]) -> [String] {
        list.filter { $0 != uid }
    }

    /// Moves `uid` by `offset` places (negative = higher priority), clamped.
    public static func moving(_ uid: String, by offset: Int, in list: [String]) -> [String] {
        guard let i = list.firstIndex(of: uid) else { return list }
        let j = min(max(i + offset, 0), list.count - 1)
        var out = list
        out.remove(at: i)
        out.insert(uid, at: j)
        return out
    }
}

/// What the app should show and do for one direction.
public enum PinStatus: Equatable, Sendable {
    case paused
    case notConfigured                  // empty list (and, for input, no built-in mic)
    case noneAvailable(chain: [String]) // nothing in the list is connected
    case forcing(AudioDevice)
    case backingOff(AudioDevice)        // loop guard tripped
}

public enum Decision: Equatable, Sendable {
    case nothing
    case setDefault(to: AudioDevice, from: AudioDevice?)
}

/// Guards against fighting another agent (or macOS itself) that keeps
/// switching the default back: at most `maxForces` corrections within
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

/// Keeps one system default (input or output) on the first available device
/// of a priority list.
public struct PinPolicy: Sendable {
    public let direction: Direction
    public var paused = false
    public var chain: [String]
    public var limiter = ForceLimiter()

    public init(direction: Direction = .input, paused: Bool = false, chain: [String] = [],
                limiter: ForceLimiter = ForceLimiter()) {
        self.direction = direction
        self.paused = paused
        self.chain = chain
        self.limiter = limiter
    }

    public func effectiveChain(devices: [AudioDevice]) -> [String] {
        DeviceSelection.effectiveChain(chain, direction: direction, devices: devices)
    }

    public func status(devices: [AudioDevice], now: Double) -> PinStatus {
        if paused { return .paused }
        let chain = effectiveChain(devices: devices)
        if chain.isEmpty { return .notConfigured }
        guard let target = DeviceSelection.target(chain: chain, direction: direction, devices: devices) else {
            return .noneAvailable(chain: chain)
        }
        return limiter.isCoolingDown(now: now) ? .backingOff(target) : .forcing(target)
    }

    /// Decide whether to change the default. Records the force in the limiter
    /// when it decides to set it.
    public mutating func decide(defaultID: UInt32?, devices: [AudioDevice], now: Double) -> Decision {
        guard case .forcing(let target) = status(devices: devices, now: now) else { return .nothing }
        if defaultID == target.id { return .nothing }
        guard limiter.allow(now: now) else { return .nothing }
        let current = devices.first { $0.id == defaultID }
        return .setDefault(to: target, from: current)
    }
}

/// Remembers the last volume seen for each device and direction, so a device
/// gets its own volume back when it becomes the default again.
///
/// Changes are only recorded for the current default device, and not during a
/// short settling period after the default changes: a device that just
/// connected or was just switched to often reports a transient volume (or the
/// app's own restore) that shouldn't overwrite what the user chose.
public struct VolumeMemory: Equatable, Sendable {
    public var saved: [String: Float]
    public var settle: Double
    private var settlingUntil: [Direction: Double] = [:]

    public init(saved: [String: Float] = [:], settle: Double = 2) {
        self.saved = saved
        self.settle = settle
    }

    public static func key(_ uid: String, _ direction: Direction) -> String { "\(direction.rawValue):\(uid)" }

    public func volume(uid: String, direction: Direction) -> Float? {
        saved[Self.key(uid, direction)]
    }

    /// The default for `direction` just changed (or was just restored): start settling.
    public mutating func defaultChanged(_ direction: Direction, now: Double) {
        settlingUntil[direction] = now + settle
    }

    public func isSettling(_ direction: Direction, now: Double) -> Bool {
        (settlingUntil[direction] ?? -.infinity) > now
    }

    /// Records a volume reading. Returns true if it was stored (changed).
    public mutating func observe(uid: String, direction: Direction, volume: Float,
                                 isDefault: Bool, now: Double) -> Bool {
        guard isDefault, !isSettling(direction, now: now), volume.isFinite else { return false }
        let v = min(max(volume, 0), 1)
        let key = Self.key(uid, direction)
        if let old = saved[key], abs(old - v) < 0.001 { return false }
        saved[key] = v
        return true
    }

}
