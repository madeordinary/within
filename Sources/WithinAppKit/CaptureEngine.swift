import AVFoundation
import AudioToolbox
import CoreAudio
import WithinCore

public struct MicrophoneDevice: Identifiable, Equatable {
    public let id: String
    public let objectID: AudioDeviceID
    public let name: String
    public var channelCount: Int
    public var isBluetooth: Bool
    public var isBuiltIn: Bool
    public init(id: String, objectID: AudioDeviceID, name: String, channelCount: Int = 1, isBluetooth: Bool = false, isBuiltIn: Bool = false) {
        self.id = id; self.objectID = objectID; self.name = name
        self.channelCount = channelCount; self.isBluetooth = isBluetooth; self.isBuiltIn = isBuiltIn
    }
}

@MainActor
public final class CaptureEngine {
    public init() {}
    private var engine: AVAudioEngine?
    private var stoppedEngine: AVAudioEngine?
    private var stoppedDeviceUID: String?
    private var stoppedDeviceID: AudioDeviceID?
    private var activeDeviceID: AudioDeviceID?
    private var activeDeviceUID = ""
    private var captureID: UUID?
    private var mayReuseEngine = false
    private var tapInstalled = false
    private var configurationObserver: NSObjectProtocol?
    public var onConfigurationChanged: (() -> Void)?
    public private(set) var ring: AudioRing?
    public private(set) var sampleRate: Double = 0
    public private(set) var lastConfigurationChange: AudioConfigurationObservation?

    public func resetDiagnostics() { lastConfigurationChange = nil }

    public func start(deviceUID: String, channelIndex: Int = 0, limits: CaptureLimits = .dictation,
               didReach: (RecordingStartupStage) -> Void = { _ in }) throws -> AudioRing {
        guard engine == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw CaptureFailure.permission }
        // Resolve the route again on every press, including the current system default.
        guard let selected = Self.inputDevice(forUID: deviceUID) else { throw CaptureFailure.device }
        let engine: AVAudioEngine
        if stoppedDeviceUID == deviceUID, stoppedDeviceID == selected,
           let stoppedEngine, !stoppedEngine.isRunning,
           stoppedEngine.inputNode.audioUnit.flatMap(Self.currentDevice) == selected {
            engine = stoppedEngine
        } else { engine = AVAudioEngine() }
        preventReuse()
        self.engine = engine
        let id = UUID(); captureID = id; activeDeviceUID = deviceUID
        didReach(.audioEngineCreated)
        do {
            let input = engine.inputNode
            guard let unit = input.audioUnit else { throw CaptureFailure.device }
            didReach(.audioInputReady)
            if !deviceUID.isEmpty {
                // Reapplying the current device is unnecessary and may reconfigure the I/O unit.
                if Self.currentDevice(unit) != selected {
                    var device = selected
                    guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { throw CaptureFailure.device }
                }
                guard Self.currentDevice(unit) == selected else { throw CaptureFailure.device }
            }
            guard let initialDevice = Self.currentDevice(unit), initialDevice == selected,
                  Self.deviceIsAvailable(initialDevice) else { throw CaptureFailure.device }
            activeDeviceID = initialDevice
            didReach(.audioDeviceSelected)
            let inputFormat = input.inputFormat(forBus: 0)
            let format = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, format.channelCount > 0, format.sampleRate >= 8000, format.sampleRate <= 192000,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw CaptureFailure.format }
            // Never silently record a different channel than the user selected.
            guard channelIndex >= 0, channelIndex < Int(format.channelCount) else { throw CaptureFailure.format }
            let chosenChannel = channelIndex
            sampleRate = format.sampleRate
            let ring = AudioRing(capacity: limits.ringCapacity(sampleRate: sampleRate), sampleLimit: limits.sampleLimit(sampleRate: sampleRate),
                                 sampleRate: sampleRate)
            self.ring = ring
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                // The real-time callback copies only the chosen channel into a fixed C ring.
                // No actors, file I/O, heap work, logs, or queued Task per callback.
                guard let channels = buffer.floatChannelData, chosenChannel < Int(buffer.format.channelCount) else { return }
                _ = ring.push(channels[chosenChannel], count: Int(buffer.frameLength))
            }
            tapInstalled = true
            didReach(.audioTapInstalled)
            // Observe route changes BEFORE starting the engine so startup renegotiation isn't missed.
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
                // Return from AVFAudio's notification before querying or tearing down its engine.
                Task { @MainActor [weak self, weak engine] in
                    guard let self, let engine, self.engine === engine, self.captureID == id else { return }
                    let input = engine.inputNode
                    let device = input.audioUnit.flatMap { Self.currentDevice($0) }
                    let alive = device.map { Self.deviceIsAvailable($0) } ?? false
                    let currentFormat = input.outputFormat(forBus: 0)
                    let observation = AudioConfigurationObservation(
                        engineRunning: engine.isRunning,
                        deviceUnchanged: device == initialDevice,
                        deviceAvailable: alive,
                        inputFormatUnchanged: input.inputFormat(forBus: 0).isEqual(inputFormat),
                        tapFormatUnchanged: currentFormat.isEqual(format))
                    self.lastConfigurationChange = observation
                    // If the input device itself is unchanged, alive, and still has the exact same format/channels
                    // (e.g. an output-only route change like headphones plugging in), rebuild the tap on the same
                    // device and re-verify the route after restarting. Never silently switch devices or channels.
                    if !engine.isRunning, device == initialDevice, alive,
                       observation.inputFormatUnchanged,
                       currentFormat.isEqual(format),
                       chosenChannel < Int(currentFormat.channelCount),
                       let activeRing = self.ring, activeRing.status == 0 {
                        input.removeTap(onBus: 0)
                        input.installTap(onBus: 0, bufferSize: 1024, format: currentFormat) { buffer, _ in
                            guard let channels = buffer.floatChannelData, chosenChannel < Int(buffer.format.channelCount) else { return }
                            _ = activeRing.push(channels[chosenChannel], count: Int(buffer.frameLength))
                        }
                        if (try? engine.start()) != nil, engine.isRunning,
                           input.audioUnit.flatMap({ Self.currentDevice($0) }) == initialDevice,
                           Self.deviceIsAvailable(initialDevice) { return }
                    }
                    if observation.requiresStop { self.preventReuse(); self.onConfigurationChanged?() }
                }
            }
            engine.prepare()
            didReach(.audioEnginePrepared)
            try engine.start()
            // Re-verify active route after startup in case the device changed during prepare/start.
            guard engine.isRunning, Self.currentDevice(unit) == initialDevice, Self.deviceIsAvailable(initialDevice) else {
                throw CaptureFailure.device
            }
            mayReuseEngine = true
            didReach(.audioEngineStarted)
            return ring
        } catch { stop(reusingStoppedEngine: false); throw error }
    }

    private static func currentDevice(_ unit: AudioUnit) -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &device, &size) == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func deviceIsAvailable(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    public func preventReuse() {
        stoppedEngine = nil; stoppedDeviceUID = nil; stoppedDeviceID = nil; mayReuseEngine = false
    }

    public func stop(reusingStoppedEngine: Bool = true) {
        captureID = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        engine?.stop()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        ring?.close()
        if let engine {
            if reusingStoppedEngine, mayReuseEngine, !engine.isRunning, let activeDeviceID {
                stoppedEngine = engine; stoppedDeviceUID = activeDeviceUID; stoppedDeviceID = activeDeviceID
            } else { preventReuse() }
        } else if !reusingStoppedEngine { preventReuse() }
        engine = nil
        ring = nil
        activeDeviceUID = ""; activeDeviceID = nil; mayReuseEngine = false
    }

    /// Resolve just the requested route. Querying the picker also reads every device's display name.
    public static func inputDevice(forUID uid: String) -> AudioDeviceID? {
        let device: AudioDeviceID
        if uid.isEmpty {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var id = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
                  id != kAudioObjectUnknown else { return nil }
            device = id
        } else {
            guard let id = SystemOutput.device(forUID: uid) else { return nil }
            device = id
        }
        return deviceIsAvailable(device) && hasInputStreams(device) ? device : nil
    }

    private static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func inputChannelCount(_ device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 1 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 1 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let total = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        return max(1, total)
    }

    private static func transportType(_ device: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return 0 }
        return transport
    }

    public static func deviceInfo(forUID uid: String) -> MicrophoneDevice? {
        guard let id = inputDevice(forUID: uid) else { return nil }
        return makeDevice(id: id)
    }

    private static func makeDevice(id: AudioDeviceID) -> MicrophoneDevice? {
        guard hasInputStreams(id) else { return nil }
        func string(_ selector: AudioObjectPropertySelector) -> String? {
            var property = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var result: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &result) == noErr else { return nil }
            return result?.takeRetainedValue() as String?
        }
        guard let uid = string(kAudioDevicePropertyDeviceUID), let name = string(kAudioObjectPropertyName) else { return nil }
        let transport = transportType(id)
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        let builtIn = transport == kAudioDeviceTransportTypeBuiltIn
        return MicrophoneDevice(id: uid, objectID: id, name: name, channelCount: inputChannelCount(id),
                                isBluetooth: bluetooth, isBuiltIn: builtIn)
    }

    public static func devices() -> [MicrophoneDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(makeDevice).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

public enum CaptureFailure: Error { case permission, device, format, protectedInput, targetChanged }
