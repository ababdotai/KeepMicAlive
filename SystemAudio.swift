import CoreAudio
import Foundation

/// Changes only the default input route; the output route is never written.
enum SystemAudio {
    // This HAL property belongs to the calling process. Set it before starting
    // either side of the audio graph, including after a Core Audio restart.
    static func allowIdleSleep() {
        var property = address(kAudioHardwarePropertySleepingIsAllowed)
        var allowed: UInt32 = 1
        let result = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property,
                                               0, nil, UInt32(MemoryLayout<UInt32>.size), &allowed)
        if result != noErr { NSLog("Core Audio idle sleep policy unavailable (%d)", result) }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var property = address(selector), value = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &value) == noErr, value != 0 else { return nil }
        return value
    }
    static func uid(_ device: AudioDeviceID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    static var inputUID: String? { defaultDevice(kAudioHardwarePropertyDefaultInputDevice).flatMap(uid) }

    // Only needed after extended inactivity. BlackHole's device-wide running
    // flag includes our own writer, so check input streams of other processes.
    // If the HAL cannot enumerate clients, avoid interrupting a live consumer.
    static func hasInputReader(_ device: AudioDeviceID) -> Bool? {
        func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
            var property = address(selector), size: UInt32 = 0
            property.mScope = scope
            guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr else { return nil }
            guard size > 0 else { return [] }
            let stride = MemoryLayout<AudioObjectID>.stride
            var values = [AudioObjectID](repeating: 0, count: Int(size) / stride)
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &values) == noErr else { return nil }
            return Array(values.prefix(Int(size) / stride))
        }
        func value(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
            var property = address(selector), result: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &result) == noErr else { return nil }
            return result
        }
        if value(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 0 { return false }
        guard let clients = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
        for client in clients {
            guard let running = value(client, kAudioProcessPropertyIsRunningInput) else { return nil }
            if running == 0 || value(client, kAudioProcessPropertyPID) == UInt32(getpid()) { continue }
            guard let inputs = ids(client, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) else { return nil }
            if inputs.contains(device) { return true }
        }
        return false
    }

    static func inputMuted(uid target: String) -> Bool {
        var property = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return false }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &devices) == noErr,
              let device = devices.first(where: { uid($0) == target }) else { return false }
        property = address(kAudioDevicePropertyMute); property.mScope = kAudioDevicePropertyScopeInput
        var muted: UInt32 = 0; size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &property, 0, nil, &size, &muted) == noErr && muted != 0
    }
    static func selectInput(uid target: String) throws {
        var property = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        func check(_ status: OSStatus) throws {
            if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        try check(AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size))
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        try check(AudioObjectGetPropertyData(system, &property, 0, nil, &size, &devices))
        guard var device = devices.first(where: { uid($0) == target }) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        }
        var streams = address(kAudioDevicePropertyStreams)
        streams.mScope = kAudioDevicePropertyScopeInput
        var streamSize: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize))
        guard streamSize > 0 else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError)) }
        property = address(kAudioHardwarePropertyDefaultInputDevice)
        try check(AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &device))
        guard inputUID == target else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareUnspecifiedError)) }
    }
}
