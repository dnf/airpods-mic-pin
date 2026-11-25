import Testing
@testable import MicPinCore

private let mac = AudioDevice(id: 80, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone",
                              transport: .builtIn, hasInput: true)
private let speakers = AudioDevice(id: 90, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers",
                                   transport: .builtIn, hasInput: false, hasOutput: true)
private let airpods = AudioDevice(id: 120, uid: "AA-BB-CC:input", name: "Don's AirPods Pro",
                                  transport: .bluetooth, hasInput: true)
private let usb = AudioDevice(id: 130, uid: "usb-mic", name: "Blue Yeti", transport: .usb, hasInput: true)
private let all = [speakers, airpods, usb, mac]

// Output side: an interface with in and out, a hearing aid, a display's speakers.
private let m2 = AudioDevice(id: 100, uid: "motu-m2", name: "M2", transport: .usb, hasInput: true, hasOutput: true)
private let aid = AudioDevice(id: 128, uid: "aid:output", name: "Hearing aid", transport: .bluetooth,
                              hasInput: false, hasOutput: true)
private let display = AudioDevice(id: 140, uid: "display", name: "Studio Display Speakers", transport: .usb,
                                  hasInput: false, hasOutput: true)
private let capture = AudioDevice(id: 105, uid: "capture", name: "Capture card", transport: .usb, hasInput: true)

@Suite struct DeviceSelectionTests {
    @Test func builtInFoundByTransportNotName() {
        #expect(DeviceSelection.builtInMic(all) == mac)
        #expect(!mac.name.lowercased().contains("built"))
    }

    @Test func inputDevicesFilterAndSort() {
        #expect(DeviceSelection.inputDevices(all).map(\.uid) == [mac.uid, usb.uid, airpods.uid])
    }

    @Test func outputDevicesFilter() {
        #expect(DeviceSelection.devices(.output, [m2, aid, capture, display]).map(\.uid)
            == [aid.uid, m2.uid, display.uid])
    }

    @Test func inputDefaultsToBuiltInWhenNothingStored() {
        #expect(DeviceSelection.effectiveChain([], direction: .input, devices: all) == [mac.uid])
        #expect(DeviceSelection.effectiveChain([""], direction: .input, devices: all) == [mac.uid])
    }

    @Test func outputHasNoImplicitDefault() {
        #expect(DeviceSelection.effectiveChain([], direction: .output, devices: all) == [])
    }

    @Test func storedChainKeptEvenWhenAbsent() {
        #expect(DeviceSelection.effectiveChain(["usb-mic"], direction: .input, devices: [mac]) == ["usb-mic"])
    }

    @Test func noBuiltInNoStoredMeansNone() {
        #expect(DeviceSelection.effectiveChain([], direction: .input, devices: [airpods]) == [])
    }

    @Test func outputOnlyDeviceIsNotAnInput() {
        #expect(DeviceSelection.device(uid: speakers.uid, direction: .input, in: all) == nil)
        #expect(DeviceSelection.device(uid: speakers.uid, direction: .output, in: all) == speakers)
    }

    @Test func waterfallPicksFirstConnected() {
        let chain = [aid.uid, display.uid, m2.uid]
        #expect(DeviceSelection.target(chain: chain, direction: .output, devices: [m2, aid, display]) == aid)
        #expect(DeviceSelection.target(chain: chain, direction: .output, devices: [m2, display]) == display)
        #expect(DeviceSelection.target(chain: chain, direction: .output, devices: [m2]) == m2)
        #expect(DeviceSelection.target(chain: chain, direction: .output, devices: [capture]) == nil)
    }

    @Test func waterfallSkipsDevicesWrongDirection() {
        // capture is in the list but has no output.
        #expect(DeviceSelection.target(chain: [capture.uid, display.uid], direction: .output,
                                       devices: [capture, display]) == display)
    }
}

@Suite struct PriorityListTests {
    @Test func addIsIdempotent() {
        #expect(PriorityList.adding("a", to: ["a", "b"]) == ["a", "b"])
        #expect(PriorityList.adding("c", to: ["a", "b"]) == ["a", "b", "c"])
    }

    @Test func remove() {
        #expect(PriorityList.removing("a", from: ["a", "b"]) == ["b"])
    }

    @Test func moveClamps() {
        #expect(PriorityList.moving("c", by: -1, in: ["a", "b", "c"]) == ["a", "c", "b"])
        #expect(PriorityList.moving("a", by: -1, in: ["a", "b", "c"]) == ["a", "b", "c"])
        #expect(PriorityList.moving("a", by: 1, in: ["a", "b", "c"]) == ["b", "a", "c"])
        #expect(PriorityList.moving("c", by: 5, in: ["a", "b", "c"]) == ["a", "b", "c"])
        #expect(PriorityList.moving("x", by: 1, in: ["a"]) == ["a"])
    }
}

@Suite struct PinPolicyTests {
    @Test func forcesBackFromAirPods() {
        var p = PinPolicy()
        let r = p.decide(defaultID: airpods.id, devices: all, now: 0)
        #expect(r == .setDefault(to: mac, from: airpods))
    }

    @Test func nothingWhenAlreadyForced() {
        var p = PinPolicy()
        let r = p.decide(defaultID: mac.id, devices: all, now: 0)
        #expect(r == .nothing)
    }

    @Test func nothingWhenPaused() {
        var p = PinPolicy(paused: true)
        #expect(p.status(devices: all, now: 0) == .paused)
        let r = p.decide(defaultID: airpods.id, devices: all, now: 0)
        #expect(r == .nothing)
    }

    @Test func nothingWhenNoneAvailable() {
        var p = PinPolicy(chain: ["usb-mic"])
        let devices = [mac, airpods]
        #expect(p.status(devices: devices, now: 0) == .noneAvailable(chain: ["usb-mic"]))
        let r = p.decide(defaultID: airpods.id, devices: devices, now: 0)
        #expect(r == .nothing)
    }

    @Test func reconnectedDeviceWithNewIDIsMatchedByUID() {
        var p = PinPolicy(chain: ["usb-mic"])
        var usb2 = usb
        usb2.id = 999 // new AudioObjectID after reconnect
        let r = p.decide(defaultID: airpods.id, devices: [mac, airpods, usb2], now: 0)
        #expect(r == .setDefault(to: usb2, from: airpods))
    }

    @Test func unknownCurrentDefaultStillForces() {
        var p = PinPolicy()
        let r = p.decide(defaultID: nil, devices: all, now: 0)
        #expect(r == .setDefault(to: mac, from: nil))
    }

    @Test func notConfigured() {
        #expect(PinPolicy().status(devices: [airpods], now: 0) == .notConfigured)
        #expect(PinPolicy(direction: .output).status(devices: all, now: 0) == .notConfigured)
    }

    @Test func outputFallsThroughWhenHearingAidDisconnects() {
        // macOS picks the M2 when the hearing aid goes away; we move to the display.
        var p = PinPolicy(direction: .output, chain: [aid.uid, display.uid])
        #expect(p.decide(defaultID: aid.id, devices: [m2, aid, display], now: 0) == .nothing)
        #expect(p.decide(defaultID: m2.id, devices: [m2, display], now: 1) == .setDefault(to: display, from: m2))
        // Hearing aid comes back (new id): move up to it.
        var aid2 = aid
        aid2.id = 200
        #expect(p.decide(defaultID: display.id, devices: [m2, aid2, display], now: 2)
            == .setDefault(to: aid2, from: display))
    }
}

@Suite struct ForceLimiterTests {
    @Test func stopsFightingThenRecovers() {
        var p = PinPolicy(limiter: ForceLimiter(maxForces: 3, window: 10, cooldown: 30))
        for t in 0..<3 {
            let r = p.decide(defaultID: airpods.id, devices: all, now: Double(t))
            #expect(r != .nothing)
        }
        // A fourth switch-back within the window trips the guard.
        let fourth = p.decide(defaultID: airpods.id, devices: all, now: 3)
        #expect(fourth == .nothing)
        #expect(p.status(devices: all, now: 4) == .backingOff(mac))
        let during = p.decide(defaultID: airpods.id, devices: all, now: 20)
        #expect(during == .nothing)
        // After the cooldown it forces again.
        let after = p.decide(defaultID: airpods.id, devices: all, now: 34)
        #expect(after != .nothing)
        #expect(p.status(devices: all, now: 34) == .forcing(mac))
    }

    @Test func spacedOutForcesNeverTrip() {
        var l = ForceLimiter(maxForces: 2, window: 10, cooldown: 30)
        for t in stride(from: 0.0, to: 100, by: 6) {
            let ok = l.allow(now: t)
            #expect(ok)
        }
    }

    @Test func resetClearsCooldown() {
        var l = ForceLimiter(maxForces: 1, window: 10, cooldown: 30)
        let first = l.allow(now: 0), second = l.allow(now: 1)
        #expect(first && !second)
        l.reset()
        let third = l.allow(now: 2)
        #expect(third)
    }
}

@Suite struct VolumeMemoryTests {
    @Test func recordsOnlyForDefaultOutsideSettling() {
        var m = VolumeMemory(settle: 2)
        let notDefault = m.observe(uid: "a", direction: .output, volume: 0.5, isDefault: false, now: 10)
        m.defaultChanged(.output, now: 10)
        let settling = m.observe(uid: "a", direction: .output, volume: 0.3, isDefault: true, now: 11)
        let settled = m.observe(uid: "a", direction: .output, volume: 0.4, isDefault: true, now: 12.5)
        // Same value isn't a change.
        let same = m.observe(uid: "a", direction: .output, volume: 0.4, isDefault: true, now: 13)
        #expect(!notDefault && !settling && settled && !same)
        #expect(m.volume(uid: "a", direction: .output) == 0.4)
        #expect(m.volume(uid: "a", direction: .input) == nil) // input tracked separately
    }

    @Test func settlingIsPerDirection() {
        var m = VolumeMemory(settle: 2)
        m.defaultChanged(.output, now: 0)
        let recorded = m.observe(uid: "mic", direction: .input, volume: 0.7, isDefault: true, now: 1)
        #expect(recorded)
    }

    @Test func clampsToUnitRange() {
        var m = VolumeMemory()
        _ = m.observe(uid: "a", direction: .output, volume: 1.5, isDefault: true, now: 0)
        #expect(m.volume(uid: "a", direction: .output) == 1)
    }
}
