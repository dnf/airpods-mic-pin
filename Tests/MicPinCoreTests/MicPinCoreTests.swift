import Testing
@testable import MicPinCore

private let mac = AudioDevice(id: 80, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone",
                              transport: .builtIn, hasInput: true)
private let speakers = AudioDevice(id: 90, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers",
                                   transport: .builtIn, hasInput: false)
private let airpods = AudioDevice(id: 120, uid: "AA-BB-CC:input", name: "Don's AirPods Pro",
                                  transport: .bluetooth, hasInput: true)
private let usb = AudioDevice(id: 130, uid: "usb-mic", name: "Blue Yeti", transport: .usb, hasInput: true)
private let all = [speakers, airpods, usb, mac]

@Suite struct DeviceSelectionTests {
    @Test func builtInFoundByTransportNotName() {
        #expect(DeviceSelection.builtInMic(all) == mac)
        #expect(!mac.name.lowercased().contains("built"))
    }

    @Test func inputDevicesFilterAndSort() {
        #expect(DeviceSelection.inputDevices(all).map(\.uid) == [mac.uid, usb.uid, airpods.uid])
    }

    @Test func defaultsToBuiltInWhenNothingStored() {
        #expect(DeviceSelection.forcedUID(stored: nil, devices: all) == mac.uid)
        #expect(DeviceSelection.forcedUID(stored: "", devices: all) == mac.uid)
    }

    @Test func storedUIDWinsEvenWhenAbsent() {
        #expect(DeviceSelection.forcedUID(stored: "usb-mic", devices: [mac]) == "usb-mic")
    }

    @Test func noBuiltInNoStoredMeansNone() {
        #expect(DeviceSelection.forcedUID(stored: nil, devices: [airpods]) == nil)
    }

    @Test func outputOnlyDeviceIsNotAForcedInput() {
        #expect(DeviceSelection.device(uid: speakers.uid, in: all) == nil)
    }
}
@Suite struct PinPolicyTests {
    @Test func forcesBackFromAirPods() {
        var p = PinPolicy()
        let r = p.decide(defaultInputID: airpods.id, devices: all, now: 0)
        #expect(r == .setDefaultInput(to: mac, from: airpods))
    }

    @Test func nothingWhenAlreadyForced() {
        var p = PinPolicy()
        let r = p.decide(defaultInputID: mac.id, devices: all, now: 0)
        #expect(r == .nothing)
    }

    @Test func nothingWhenPaused() {
        var p = PinPolicy(paused: true)
        #expect(p.status(devices: all, now: 0) == .paused)
        let r = p.decide(defaultInputID: airpods.id, devices: all, now: 0)
        #expect(r == .nothing)
    }

    @Test func nothingWhenForcedDeviceMissing() {
        var p = PinPolicy(storedUID: "usb-mic")
        let devices = [mac, airpods]
        #expect(p.status(devices: devices, now: 0) == .forcedDeviceMissing(uid: "usb-mic"))
        let r = p.decide(defaultInputID: airpods.id, devices: devices, now: 0)
        #expect(r == .nothing)
    }

    @Test func reconnectedDeviceWithNewIDIsMatchedByUID() {
        var p = PinPolicy(storedUID: "usb-mic")
        var usb2 = usb
        usb2.id = 999 // new AudioObjectID after reconnect
        let r = p.decide(defaultInputID: airpods.id, devices: [mac, airpods, usb2], now: 0)
        #expect(r == .setDefaultInput(to: usb2, from: airpods))
    }

    @Test func unknownCurrentDefaultStillForces() {
        var p = PinPolicy()
        let r = p.decide(defaultInputID: nil, devices: all, now: 0)
        #expect(r == .setDefaultInput(to: mac, from: nil))
    }

    @Test func noForcedDevice() {
        let p = PinPolicy()
        #expect(p.status(devices: [airpods], now: 0) == .noForcedDevice)
    }
}

@Suite struct ForceLimiterTests {
    @Test func stopsFightingThenRecovers() {
        var p = PinPolicy(limiter: ForceLimiter(maxForces: 3, window: 10, cooldown: 30))
        for t in 0..<3 {
            let r = p.decide(defaultInputID: airpods.id, devices: all, now: Double(t))
            #expect(r != .nothing)
        }
        // A fourth switch-back within the window trips the guard.
        let fourth = p.decide(defaultInputID: airpods.id, devices: all, now: 3)
        #expect(fourth == .nothing)
        #expect(p.status(devices: all, now: 4) == .backingOff(mac))
        let during = p.decide(defaultInputID: airpods.id, devices: all, now: 20)
        #expect(during == .nothing)
        // After the cooldown it forces again.
        let after = p.decide(defaultInputID: airpods.id, devices: all, now: 34)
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
