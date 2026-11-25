import AudioToolbox
import CoreAudio
import Foundation
import MicPinCore

/// Thin wrapper over the modern CoreAudio object API
/// (AudioObjectGetPropertyData / AudioObjectSetPropertyData / listener blocks).
enum CoreAudioSystem {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: Reading

    static func deviceIDs() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func selector(_ direction: Direction) -> AudioObjectPropertySelector {
        direction == .input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    }

    static func scope(_ direction: Direction) -> AudioObjectPropertyScope {
        direction == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    }

    static func defaultID(_ direction: Direction) -> AudioObjectID? {
        var addr = address(selector(direction))
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// Usable in a direction: has at least one stream in that scope and doesn't
    /// refuse to be the default device (if it can't say, assume it can).
    static func supports(_ id: AudioObjectID, _ direction: Direction) -> Bool {
        var addr = address(kAudioDevicePropertyStreams, scope(direction))
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return false }
        return (uint32(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope(direction)) ?? 1) != 0
    }

    static func transport(_ raw: UInt32) -> Transport {
        switch raw {
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeBluetooth: .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: .bluetoothLE
        case kAudioDeviceTransportTypeUSB: .usb
        case kAudioDeviceTransportTypeVirtual: .virtual
        case kAudioDeviceTransportTypeAggregate: .aggregate
        default: .other(raw)
        }
    }

    static func device(_ id: AudioObjectID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? uid
        let transport = transport(uint32(id, kAudioDevicePropertyTransportType) ?? 0)
        return AudioDevice(id: id, uid: uid, name: name, transport: transport,
                           hasInput: supports(id, .input), hasOutput: supports(id, .output))
    }

    static func devices() -> [AudioDevice] { deviceIDs().compactMap(device) }

    /// Whether any process (this one or another) is doing I/O on the device,
    /// e.g. a call app holding the AirPods mic.
    static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        (uint32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    // MARK: Volume

    /// The "virtual main" volume: the one the volume keys and the Sound menu
    /// control, mapped by the HAL onto whatever channels the device has.
    static func volumeAddress(_ direction: Direction) -> AudioObjectPropertyAddress {
        address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope(direction))
    }

    /// Whether the device has a software volume we can read and set (an audio
    /// interface with hardware knobs usually doesn't).
    static func hasSettableVolume(_ id: AudioObjectID, _ direction: Direction) -> Bool {
        var addr = volumeAddress(direction)
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    static func volume(_ id: AudioObjectID, _ direction: Direction) -> Float? {
        var addr = volumeAddress(direction)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    @discardableResult
    static func setVolume(_ id: AudioObjectID, _ direction: Direction, _ volume: Float) -> OSStatus {
        var addr = volumeAddress(direction)
        var value = Float32(volume)
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    // MARK: Writing

    @discardableResult
    static func setDefault(_ direction: Direction, _ id: AudioObjectID) -> OSStatus {
        var addr = address(selector(direction))
        var value = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value)
    }

    // MARK: Listening

    /// Registers a listener block on the system object. Returns a token that
    /// removes it.
    static func listen(_ selector: AudioObjectPropertySelector, queue: DispatchQueue,
                       _ handler: @escaping @Sendable () -> Void) -> ListenerToken? {
        let token = listen(object: system, address(selector), queue: queue, handler)
        if token != nil { Log.audio.info("listener registered for \(fourCC(selector), privacy: .public)") }
        return token
    }

    /// Registers a listener block on any audio object (e.g. a device's volume).
    static func listen(object: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue,
                       _ handler: @escaping @Sendable () -> Void) -> ListenerToken? {
        var addr = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(object, &addr, queue, block)
        guard status == noErr else {
            Log.audio.error("AudioObjectAddPropertyListenerBlock(\(object), \(fourCC(address.mSelector), privacy: .public)) failed: \(status)")
            return nil
        }
        return ListenerToken(object: object, address: addr, queue: queue, block: block)
    }

    final class ListenerToken {
        private let object: AudioObjectID
        private var address: AudioObjectPropertyAddress
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock

        init(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue,
             block: @escaping AudioObjectPropertyListenerBlock) {
            self.object = object
            self.address = address
            self.queue = queue
            self.block = block
        }

        deinit {
            // Fails harmlessly if the device has already gone away.
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) { return String(decoding: bytes, as: UTF8.self) }
        return String(v)
    }
}
