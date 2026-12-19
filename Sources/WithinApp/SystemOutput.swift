import CoreAudio
import Foundation
import WithinCore

/// Public Core Audio access for the opt-in "mute while dictating" setting: the default
/// output device's mute switch and which apps are playing or recording. Reads no audio.
enum SystemOutput {
    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultOutputDevice() -> AudioObjectID? {
        var property = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func uid(of device: AudioObjectID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    static func device(forUID uid: String) -> AudioObjectID? {
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// `nil` when the device has no settable output mute switch.
    static func isMuted(_ device: AudioObjectID) -> Bool? {
        var property = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(device, &property) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &property, 0, nil, &size, &muted) == noErr ? muted != 0 : nil
    }

    static func canMute(_ device: AudioObjectID) -> Bool {
        var property = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &property) && AudioObjectIsPropertySettable(device, &property, &settable) == noErr && settable.boolValue
    }

    @discardableResult static func setMuted(_ device: AudioObjectID, _ muted: Bool) -> Bool {
        var property = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var value: UInt32 = muted ? 1 : 0
        guard AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr else { return false }
        return (isMuted(device) ?? muted) == muted
    }

    /// Audio clients by bundle ID with running input/output flags; empty where unsupported.
    /// An active process whose bundle ID can't be read is still included with an empty ID so
    /// an unbundled call helper using the microphone isn't silently ignored.
    static func audioClients() -> [AudioClientSnapshot] {
        var property = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size) == noErr else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            func flag(_ selector: AudioObjectPropertySelector) -> Bool {
                var flagProperty = address(selector)
                var value: UInt32 = 0
                var valueSize = UInt32(MemoryLayout<UInt32>.size)
                return AudioObjectGetPropertyData(object, &flagProperty, 0, nil, &valueSize, &value) == noErr && value != 0
            }
            var bundleProperty = address(kAudioProcessPropertyBundleID)
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let id: String? = AudioObjectGetPropertyData(object, &bundleProperty, 0, nil, &bundleSize, &bundle) == noErr
                ? bundle?.takeRetainedValue() as String? : nil
            let runningInput = flag(kAudioProcessPropertyIsRunningInput)
            let runningOutput = flag(kAudioProcessPropertyIsRunningOutput)
            guard id != nil || runningInput || runningOutput else { return nil }
            return AudioClientSnapshot(bundleID: id ?? "", runningInput: runningInput, runningOutput: runningOutput)
        }
    }
}
