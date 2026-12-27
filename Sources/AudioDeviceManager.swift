import CoreAudio
import Foundation

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let hasInput: Bool
    let hasOutput: Bool
}

enum AudioDeviceManager {

    static func allDevices() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return [] }

        return ids.compactMap { buildDevice($0) }
    }

    static func outputDevices() -> [AudioDevice] {
        allDevices().filter { $0.hasOutput }
    }

    static func defaultOutputDevice() -> AudioDevice? {
        guard let id = defaultOutputDeviceID() else { return nil }
        return buildDevice(id)
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr else { return nil }
        return deviceID
    }

    /// Nominal sample rate of a device (or aggregate); nil if unavailable.
    static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr
        else { return nil }
        return rate
    }

    /// The rate the DSP chain must be designed for. The IOProc runs at the
    /// aggregate's rate, and Core Audio converts the tap to match it. The tap's
    /// own format can report a different rate (seen: tap 48 kHz while the
    /// device ran at 96 kHz), so it is only a fallback.
    static func processingSampleRate(aggregate: Double?, tap: Double) -> Double {
        for rate in [aggregate ?? 0, tap] where rate.isFinite && rate > 0 {
            return rate
        }
        return 48000
    }

    /// Whether every stream of the device hands its IOProc Float32 samples,
    /// the only format the DSP chain reads and writes. Core Audio does this for
    /// all ordinary devices. A stream that cannot be queried counts as fine, so
    /// that only a format known to be wrong stops the engine.
    static func usesFloat32Streams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return true }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &streams) == noErr else { return true }
        address.mSelector = kAudioStreamPropertyVirtualFormat
        return streams.allSatisfy { stream in
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr else { return true }
            return isFloat32(format)
        }
    }

    static func isFloat32(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
    }

    // MARK: - Private helpers

    private static func buildDevice(_ deviceID: AudioDeviceID) -> AudioDevice? {
        guard let name = stringProperty(deviceID, selector: kAudioObjectPropertyName),
              let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
        else { return nil }

        let inp = channelCount(deviceID, scope: kAudioObjectPropertyScopeInput) > 0
        let out = channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput) > 0
        return AudioDevice(id: deviceID, name: name, uid: uid, hasInput: inp, hasOutput: out)
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size > 0 else { return nil }

        var result: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &result) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfStr = result?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private static func channelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size > 0 else { return 0 }

        let bytes = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bytes.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bytes) == noErr
        else { return 0 }

        let abl = bytes.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
