import Foundation
import AVFoundation
import CoreAudio
import FluidAudio
import WithinAppKit
import WithinCore
import Darwin

/// Developer reports are owner-only (0600), and never follow a link. In Release builds, only new files may be created
/// (`O_EXCL`) so `--native-checks` can never overwrite an existing file on disk.
func writeReport(_ report: [String: Any], to url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    #if DEBUG
    let flags = O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW
    #else
    let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW
    #endif
    let descriptor = open(url.path, flags, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    guard fchmod(descriptor, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    try handle.write(contentsOf: data)
}

/// Developer-only, file-backed substitute for microphone capture. It exercises
/// the production C ring, resampler, incremental inference, and final flush.
func streamBenchmark() async {
    guard CommandLine.arguments.count == 5 else { print("Usage: Within --stream-benchmark model-directory fixture-audio output-json"); exit(2) }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        defer { URLProtocol.unregisterClass(OfflineProbe.self) }
        let manifest = try loadManifest()
        let requested = ProcessInfo.processInfo.environment["WITHIN_SPEECH_PLACEMENT"]
        guard let placement = requested.map(LocalSpeech.Placement.benchmark) ?? .shipping else { print("WITHIN_SPEECH_PLACEMENT must be decoder-encoder, each ane, cpu or gpu."); exit(2) }
        let speech = LocalSpeech(placement: placement)
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[3]))
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount > 0, file.length > 1600,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else { throw SpeechFailure.format }
        try file.read(into: buffer)
        guard let pointer = buffer.floatChannelData?[0] else { throw SpeechFailure.format }
        let samples = Array(UnsafeBufferPointer(start: pointer, count: Int(buffer.frameLength)))
        let rate = format.sampleRate
        let clock = ContinuousClock()
        let start = clock.now
        try await speech.prepare(directory: URL(fileURLWithPath: CommandLine.arguments[2]), manifest: manifest)
        let loaded = clock.now
        let ring = AudioRing(capacity: Int(rate * 20), sampleLimit: UInt64(rate * 300))
        let recordingStart = clock.now
        let block = Int(rate / 10)
        // Exercise the dictation startup order with a known first block already in memory.
        let first = min(block, samples.count)
        let firstStatus = samples.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: first) }
        guard firstStatus == 0 else { throw SpeechFailure.format }
        let recognition = Task {
            let start = clock.now
            try await speech.begin()
            let ready = clock.now
            let text = try await speech.consume(ring, sampleRate: rate)
            return (text, start, ready)
        }
        try await clock.sleep(until: recordingStart.advanced(by: .seconds(Double(first) / rate)))
        for offset in stride(from: first, to: samples.count, by: block) {
            let count = min(block, samples.count - offset)
            let status = samples.withUnsafeBufferPointer { ring.push($0.baseAddress!.advanced(by: offset), count: count) }
            if status != 0 { break }
            let next = recordingStart.advanced(by: .seconds(Double(offset + count) / rate))
            try await clock.sleep(until: next)
        }
        ring.close()
        let stopped = clock.now
        let (text, decoderStart, decoderReady) = try await recognition.value
        let finished = clock.now
        guard OfflineProbe.requestCount == 0, ring.status != 2 else { throw SpeechFailure.unexpectedNetwork }
        func seconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
            let value = from.duration(to: to).components; return Double(value.seconds) + Double(value.attoseconds) / 1e18
        }
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let report: [String: Any] = ["fixtureOnly": true, "pacedAtRealTime": true, "sdkOfflineMode": ModelHub.offlineMode,
            "audioSeconds": Double(samples.count) / rate, "capturedSeconds": Double(ring.samplesCaptured) / rate,
            "loadSeconds": seconds(start, loaded), "captureWallSeconds": seconds(recordingStart, stopped),
            "decoderSetupSeconds": seconds(decoderStart, decoderReady), "samplesBufferedBeforeDecoder": first,
            "releaseToResultSeconds": seconds(stopped, finished), "ringCapacitySamples": ring.capacity,
            "ringFinalStatus": ring.status, "peakResidentBytes": usage.ru_maxrss, "interceptedNetworkRequests": OfflineProbe.requestCount,
            "syntheticFixtureTranscript": text, "modelRevision": manifest.revision,
            "placement": placement.label]
        try writeReport(report, to: URL(fileURLWithPath: CommandLine.arguments[4]))
        await speech.unload()
        print("Paced local fixture run completed. No microphone was opened."); exit(0)
    } catch { print("Paced fixture check failed."); exit(1) }
}

/// Lock-protected latest update from the speech actor. Holds counts, never writes text to disk.
private final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(wall: Double, confirmed: Int, volatile: Int)] = []
    private var latest = (confirmed: 0, volatile: 0)
    private let start = ContinuousClock.now
    func record(_ confirmed: String, _ volatile: String) {
        let elapsed = ContinuousClock.now - start
        let wall = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        lock.lock(); defer { lock.unlock() }
        entries.append((wall, confirmed.count, volatile.count)); latest = (confirmed.count, volatile.count)
    }
    var snapshot: [(wall: Double, confirmed: Int, volatile: Int)] { lock.lock(); defer { lock.unlock() }; return entries }
    var current: (confirmed: Int, volatile: Int) { lock.lock(); defer { lock.unlock() }; return latest }
}

func physicalFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func loadFixture(_ path: String) throws -> (samples: [Float], rate: Double) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = file.processingFormat
    guard format.commonFormat == .pcmFormatFloat32, format.channelCount > 0, file.length > 1600,
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else { throw SpeechFailure.format }
    try file.read(into: buffer)
    guard let pointer = buffer.floatChannelData?[0] else { throw SpeechFailure.format }
    return (Array(UnsafeBufferPointer(start: pointer, count: Int(buffer.frameLength))), format.sampleRate)
}

/// Developer-only: real-time-paced fixture with live updates. Reports update timing and an
/// estimated text lag from character counts; the report contains no transcript text.
func liveTextBenchmark() async {
    guard CommandLine.arguments.count >= 6, let limit = Double(CommandLine.arguments[4]) else {
        print("Usage: Within --live-text-benchmark model-directory fixture-audio seconds output-json [chunk-seconds]"); exit(2)
    }
    let chunk = CommandLine.arguments.count == 7 ? Double(CommandLine.arguments[6]) : nil
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        defer { URLProtocol.unregisterClass(OfflineProbe.self) }
        let (all, rate) = try loadFixture(CommandLine.arguments[3])
        let samples = Array(all.prefix(Int(min(limit, Double(all.count) / rate) * rate)))
        let speech = LocalSpeech()
        try await speech.prepare(directory: URL(fileURLWithPath: CommandLine.arguments[2]), manifest: try loadManifest())
        let config = chunk.map { SlidingWindowAsrConfig(chunkSeconds: $0, hypothesisChunkSeconds: 1, leftContextSeconds: min(3, 13 - $0),
            rightContextSeconds: 2, minContextForConfirmation: 10, confirmationThreshold: 0.85) } ?? .default
        try await speech.begin(config: config)
        let ring = AudioRing(capacity: Int(rate * 20), sampleLimit: UInt64(Double(samples.count) + rate))
        let log = UpdateLog()
        let pushed = PushedCounter()
        let recognition = Task { try await speech.consume(ring, sampleRate: rate) { confirmed, volatile in
            log.record(confirmed, volatile); pushed.mark()
        } }
        let clock = ContinuousClock()
        let start = clock.now
        let block = Int(rate / 10)
        for offset in stride(from: 0, to: samples.count, by: block) {
            let count = min(block, samples.count - offset)
            let status = samples.withUnsafeBufferPointer { ring.push($0.baseAddress!.advanced(by: offset), count: count) }
            if status != 0 { break }
            pushed.set(Double(offset + count) / rate)
            try await clock.sleep(until: start.advanced(by: .seconds(Double(offset + count) / rate)))
        }
        ring.close()
        let final = try await recognition.value
        guard OfflineProbe.requestCount == 0 else { throw SpeechFailure.unexpectedNetwork }
        let audio = Double(samples.count) / rate
        let entries = log.snapshot
        let positions = pushed.marks
        let finalCount = max(1, final.count)
        var confirmedLags: [Double] = [], shownLags: [Double] = []
        for (index, entry) in entries.enumerated() where index < positions.count && positions[index] > 15 {
            confirmedLags.append(positions[index] - Double(entry.confirmed) / Double(finalCount) * audio)
            shownLags.append(positions[index] - Double(entry.confirmed + entry.volatile + 1) / Double(finalCount) * audio)
        }
        func median(_ v: [Double]) -> Double { v.isEmpty ? -1 : v.sorted()[v.count / 2] }
        func p90(_ v: [Double]) -> Double { v.isEmpty ? -1 : v.sorted()[min(v.count - 1, Int(Double(v.count) * 0.9))] }
        let gaps = zip(entries.dropFirst(), entries).map { $0.wall - $1.wall }
        let report: [String: Any] = ["fixtureOnly": true, "pacedAtRealTime": true, "audioSeconds": audio,
            "updates": entries.count, "firstUpdateWallSeconds": entries.first?.wall ?? -1,
            "firstNonEmptyTextAudioSeconds": zip(entries, positions).first { $0.0.confirmed + $0.0.volatile > 0 }?.1 ?? -1,
            "medianUpdateGapSeconds": median(gaps), "estimatedConfirmedLagSecondsMedian": median(confirmedLags),
            "estimatedConfirmedLagSecondsP90": p90(confirmedLags), "estimatedShownLagSecondsMedian": median(shownLags),
            "estimatedShownLagSecondsP90": p90(shownLags), "finalCharacters": final.count,
            "chunkSeconds": config.chunkSeconds, "leftContextSeconds": config.leftContextSeconds, "rightContextSeconds": config.rightContextSeconds,
            "syntheticFixtureTranscript": final,
            "lagMethod": "character share of final transcript × audio pushed; assumes even speech density; estimate only",
            "interceptedNetworkRequests": OfflineProbe.requestCount]
        try writeReport(report, to: URL(fileURLWithPath: CommandLine.arguments[5]))
        await speech.unload()
        print("Live-text fixture run completed. No microphone was opened."); exit(0)
    } catch { print("Live-text fixture check failed."); exit(1) }
}

/// Audio position at each update, recorded by the feeder; counts only.
private final class PushedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var position = 0.0
    private var positions: [Double] = []
    func set(_ seconds: Double) { lock.lock(); position = seconds; lock.unlock() }
    func mark() { lock.lock(); positions.append(position); lock.unlock() }
    var marks: [Double] { lock.lock(); defer { lock.unlock() }; return positions }
}

/// Developer-only: loops a fixture faster than real time through one session and samples
/// memory each simulated minute. Answers whether long Notes sessions need segment rollover.
func longSessionSoak() async {
    guard CommandLine.arguments.count == 6, let minutes = Double(CommandLine.arguments[4]) else {
        print("Usage: Within --long-session-soak model-directory fixture-audio minutes output-json"); exit(2)
    }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        defer { URLProtocol.unregisterClass(OfflineProbe.self) }
        let (samples, rate) = try loadFixture(CommandLine.arguments[3])
        let total = Int(minutes * 60 * rate)
        let speech = LocalSpeech()
        let clock = ContinuousClock()
        let start = clock.now
        func elapsed() -> Double { let c = start.duration(to: clock.now).components; return Double(c.seconds) + Double(c.attoseconds) / 1e18 }
        let baseline = physicalFootprintMB()
        try await speech.prepare(directory: URL(fileURLWithPath: CommandLine.arguments[2]), manifest: try loadManifest())
        let loaded = physicalFootprintMB()
        try await speech.begin()
        let ring = AudioRing(capacity: Int(rate * 20), sampleLimit: UInt64(total) + UInt64(rate))
        let log = UpdateLog()
        let recognition = Task { try await speech.consume(ring, sampleRate: rate) { log.record($0, $1) } }
        var minutesLog: [[String: Double]] = []
        let block = Int(rate / 10)
        var fed = 0, nextMinute = Int(60 * rate)
        while fed < total {
            if ring.pending > ring.capacity / 2 { try await Task.sleep(for: .milliseconds(5)); continue }
            let offset = fed % samples.count
            let count = min(block, samples.count - offset, total - fed)
            let status = samples.withUnsafeBufferPointer { ring.push($0.baseAddress!.advanced(by: offset), count: count) }
            if status != 0 { throw SpeechFailure.busy }
            fed += count
            if fed >= nextMinute {
                let latest = log.current
                minutesLog.append(["simulatedMinute": Double(nextMinute) / rate / 60, "wallSeconds": elapsed(),
                    "physicalFootprintMB": physicalFootprintMB(), "confirmedCharacters": Double(latest.confirmed), "updates": Double(log.snapshot.count)])
                nextMinute += Int(60 * rate)
            }
        }
        ring.close()
        let closed = elapsed()
        let final = try await recognition.value
        let finished = elapsed()
        guard OfflineProbe.requestCount == 0, ring.status != 2 else { throw SpeechFailure.unexpectedNetwork }
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let report: [String: Any] = ["fixtureOnly": true, "fasterThanRealTime": true, "simulatedMinutes": minutes,
            "baselineFootprintMB": baseline, "afterModelLoadFootprintMB": loaded, "perMinute": minutesLog,
            "finalFlushSeconds": finished - closed, "totalWallSeconds": finished, "finalCharacters": final.count,
            "peakResidentBytes": usage.ru_maxrss, "ringFinalStatus": ring.status, "interceptedNetworkRequests": OfflineProbe.requestCount]
        try writeReport(report, to: URL(fileURLWithPath: CommandLine.arguments[5]))
        await speech.unload()
        print("Long-session fixture soak completed. No microphone was opened."); exit(0)
    } catch { print("Long-session fixture soak failed."); exit(1) }
}

// MARK: Meetings feasibility (developer-only)

/// Lists audio clients by bundle ID with their running-input/output flags. This is the
/// meeting-detection signal: it reads no window titles, audio, or call content.
func audioProcessList() {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { print("Process list unavailable."); exit(1) }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects) == noErr else { print("Process list unavailable."); exit(1) }
    print("audio processes: \(objects.count)")
    for object in objects {
        let bundle = CoreAudioProperty.string(object, kAudioProcessPropertyBundleID) ?? "(none)"
        let input = CoreAudioProperty.uint32(object, kAudioProcessPropertyIsRunningInput) ?? 0
        let output = CoreAudioProperty.uint32(object, kAudioProcessPropertyIsRunningOutput) ?? 0
        print("\(bundle)\tinput=\(input)\toutput=\(output)")
    }
    exit(0)
}

/// Plays a synthetic fixture through afplay, taps only that process (muted so nothing is
/// heard), and transcribes the tapped audio locally. Measures app-audio capture quality.
@available(macOS 14.2, *)
func appAudioTapFixture() async {
    guard CommandLine.arguments.count >= 6, let seconds = Double(CommandLine.arguments[4]) else {
        print("Usage: Within --app-audio-tap-fixture model-directory fixture-audio seconds output-json [muted|mutedWhenTapped]"); exit(2)
    }
    // Fixture-only muting keeps the test silent. Real meetings must tap unmuted so the call stays audible.
    let alwaysMuted = CommandLine.arguments.count == 7 && CommandLine.arguments[6] == "muted"
    var report: [String: Any] = ["fixtureOnly": true, "tappedProcess": "afplay", "muted": true]
    let output = URL(fileURLWithPath: CommandLine.arguments[5])
    func finish(_ code: Int32) -> Never {
        _ = try? writeReport(report, to: output)
        exit(code)
    }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        let (all, rate) = try loadFixture(CommandLine.arguments[3])
        // Two seconds of leading silence let the muted tap attach before any sound starts.
        let samples = [Float](repeating: 0, count: Int(rate * 2)) + Array(all.prefix(Int(seconds * rate)))
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("within-tap-fixture-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: wav) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { throw SpeechFailure.format }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try AVAudioFile(forWriting: wav, settings: format.settings).write(from: buffer)

        let speech = LocalSpeech()
        try await speech.prepare(directory: URL(fileURLWithPath: CommandLine.arguments[2]), manifest: try loadManifest())
        try await speech.begin()

        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [wav.path]
        try player.run()
        var processObject = AudioObjectID(kAudioObjectUnknown)
        for _ in 0..<60 where processObject == kAudioObjectUnknown {
            var pid = player.processIdentifier
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &processObject)
            if processObject == kAudioObjectUnknown { try await Task.sleep(for: .milliseconds(25)) }
        }
        report["processObjectFound"] = processObject != kAudioObjectUnknown
        guard processObject != kAudioObjectUnknown else { player.terminate(); finish(1) }

        let description = CATapDescription(stereoMixdownOfProcesses: [processObject])
        report["defaultTapUUIDWasZero"] = description.uuid.uuidString == "00000000-0000-0000-0000-000000000000"
        description.uuid = UUID()
        description.muteBehavior = alwaysMuted ? .muted : .mutedWhenTapped
        report["muteBehavior"] = alwaysMuted ? "muted" : "mutedWhenTapped"
        description.isPrivate = true
        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tap)
        report["tapStatus"] = tapStatus
        guard tapStatus == noErr else { player.terminate(); finish(1) }
        defer { AudioHardwareDestroyProcessTap(tap) }

        let outputUID = AppAudioTap.outputUID(kAudioHardwarePropertyDefaultSystemOutputDevice) ?? ""
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Within fixture tap", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]]]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        report["aggregateStatus"] = aggregateStatus
        guard aggregateStatus == noErr else { player.terminate(); finish(1) }
        defer { AudioHardwareDestroyAggregateDevice(aggregate) }

        var tapFormat = AudioStreamBasicDescription()
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &formatSize, &tapFormat)
        let tapRate = tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48_000
        report["tapSampleRate"] = tapRate; report["tapChannels"] = tapFormat.mChannelsPerFrame

        let ring = AudioRing(capacity: Int(tapRate * 20), sampleLimit: UInt64(tapRate * (seconds + 30)))
        let mono = UnsafeMutablePointer<Float>.allocate(capacity: 16_384)
        defer { mono.deallocate() }
        // Spike-only counters, written on the IO thread and read after the device stops.
        let counters = UnsafeMutablePointer<Int>.allocate(capacity: 3)
        counters.initialize(repeating: 0, count: 3)
        defer { counters.deallocate() }
        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) { _, input, _, _, _ in
            // Real-time path: downmix interleaved channels into a preallocated buffer, push to the ring.
            counters[0] += 1
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            counters[1] = max(counters[1], list.count)
            for buffer in list {
                counters[2] += Int(buffer.mDataByteSize)
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                let frames = min(16_384, Int(buffer.mDataByteSize) / (4 * channels))
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += data[frame * channels + channel] }
                    mono[frame] = sum / Float(channels)
                }
                _ = ring.push(mono, count: frames)
            }
        }
        report["ioProcStatus"] = procStatus
        guard procStatus == noErr, let procID else { player.terminate(); finish(1) }
        defer { AudioDeviceDestroyIOProcID(aggregate, procID) }
        report["startStatus"] = AudioDeviceStart(aggregate, procID)

        let recognition = Task { try await speech.consume(ring, sampleRate: tapRate) }
        while player.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(500))
        AudioDeviceStop(aggregate, procID)
        ring.close()
        let text = try await recognition.value
        await speech.unload()
        report["ioCallbacks"] = counters[0]; report["maxInputBuffers"] = counters[1]; report["inputBytes"] = counters[2]
        report["capturedSeconds"] = Double(ring.samplesCaptured) / tapRate
        report["captureMeanEnergy"] = ring.meanEnergy
        report["likelySilentBecauseNotPermitted"] = ring.meanEnergy < 0.0000002
        report["syntheticFixtureTranscript"] = text
        report["interceptedNetworkRequests"] = OfflineProbe.requestCount
        print("App-audio tap fixture completed. No microphone was opened.")
        finish(0)
    } catch {
        report["error"] = "\(type(of: error))"
        print("App-audio tap fixture failed."); finish(1)
    }
}

/// Lock-protected builder shared by both stream callbacks in the fixture.
private final class SharedTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var builder = MeetingTranscriptBuilder()
    func update(_ source: MeetingSource, _ text: String, at offset: Double) { lock.lock(); builder.update(source, transcript: text, at: offset); lock.unlock() }
    var segments: [MeetingSegment] { lock.lock(); defer { lock.unlock() }; return builder.segments }
}

/// Developer-only: "Others" through a muted per-app tap of afplay and "You" from a second
/// real-time fixture ring, transcribed concurrently and merged into labelled turns.
@available(macOS 14.2, *)
func twoStreamMeetingFixture() async {
    guard CommandLine.arguments.count == 6, let seconds = Double(CommandLine.arguments[4]) else {
        print("Usage: Within --two-stream-meeting-fixture model-directory fixture-audio seconds output-json"); exit(2)
    }
    var report: [String: Any] = ["fixtureOnly": true, "othersVia": "muted per-app tap of afplay", "youVia": "real-time fixture ring (no microphone)"]
    let output = URL(fileURLWithPath: CommandLine.arguments[5])
    func finish(_ code: Int32) -> Never {
        _ = try? writeReport(report, to: output); exit(code)
    }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        let (all, rate) = try loadFixture(CommandLine.arguments[3])
        let count = Int(seconds * rate)
        let others = [Float](repeating: 0, count: Int(rate * 2)) + Array(all.prefix(count))
        let you = Array(all.dropFirst(Int(150 * rate)).prefix(count))
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("within-two-stream-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: wav) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(others.count)) else { throw SpeechFailure.format }
        buffer.frameLength = AVAudioFrameCount(others.count)
        others.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: others.count) }
        try AVAudioFile(forWriting: wav, settings: format.settings).write(from: buffer)

        let speech = LocalSpeech()
        let baseline = physicalFootprintMB()
        try await speech.prepare(directory: URL(fileURLWithPath: CommandLine.arguments[2]), manifest: try loadManifest())
        try await speech.beginStream("you")
        try await speech.beginStream("others", dedicatedModels: true)
        report["afterModelAndTwoSessionsFootprintMB"] = physicalFootprintMB(); report["baselineFootprintMB"] = baseline

        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); player.arguments = [wav.path]
        try player.run()
        var object: AudioObjectID?
        for _ in 0..<60 where object == nil {
            object = AppAudioTap.processObject(pid: player.processIdentifier)
            if object == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        guard let object else { player.terminate(); report["error"] = "no process object"; finish(1) }
        let tap = AppAudioTap()
        let othersRing = try tap.start(processes: [object], mute: .mutedWhenTapped, limits: .note)
        let youRing = AudioRing(capacity: Int(rate * 20), sampleLimit: UInt64(Double(count) + rate))
        let shared = SharedTranscript()
        let clock = ContinuousClock()
        let start = clock.now
        @Sendable func offset() -> Double { let c = start.duration(to: ContinuousClock.now).components; return Double(c.seconds) + Double(c.attoseconds) / 1e18 }
        let tapRate = tap.sampleRate
        let othersTask = Task { await speech.consumeStream("others", ring: othersRing, sampleRate: tapRate) { shared.update(.others, $0.confirmed, at: offset()) } }
        let youTask = Task { await speech.consumeStream("you", ring: youRing, sampleRate: rate) { shared.update(.you, $0.confirmed, at: offset()) } }
        var memory: [Double] = []
        let block = Int(rate / 10)
        try await clock.sleep(until: start.advanced(by: .seconds(2)))
        for position in stride(from: 0, to: you.count, by: block) {
            let n = min(block, you.count - position)
            let status = you.withUnsafeBufferPointer { youRing.push($0.baseAddress!.advanced(by: position), count: n) }
            if status != 0 { break }
            if position % Int(rate * 5) < block { memory.append(physicalFootprintMB()) }
            try await clock.sleep(until: start.advanced(by: .seconds(2 + Double(position + n) / rate)))
        }
        youRing.close()
        while player.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(500))
        let othersStatus = othersRing.status
        tap.stop()
        let closed = offset()
        let youText = try await youTask.value.checkedText()
        let othersText = try await othersTask.value.checkedText()
        shared.update(.you, youText, at: offset()); shared.update(.others, othersText, at: offset())
        await speech.unload()
        let segments = shared.segments
        report["youTranscript"] = youText; report["othersTranscript"] = othersText
        report["youRingFinalStatus"] = youRing.status; report["othersRingStatusBeforeStop"] = othersStatus
        report["othersCapturedSeconds"] = Double(othersRing.samplesCaptured) / tapRate
        report["finalFlushSeconds"] = offset() - closed
        report["footprintMBEvery5s"] = memory
        report["segments"] = segments.count
        report["segmentSources"] = segments.map { $0.source.rawValue }.joined(separator: ",")
        report["segmentOffsetsAscending"] = zip(segments, segments.dropFirst()).allSatisfy { $0.offset <= $1.offset }
        report["interceptedNetworkRequests"] = OfflineProbe.requestCount
        print("Two-stream meeting fixture completed. No microphone was opened."); finish(0)
    } catch {
        report["error"] = "\(type(of: error))"; print("Two-stream meeting fixture failed."); finish(1)
    }
}

/// Developer-only live probe for a real call: lists the meeting app's audio processes, then
/// taps them **unmuted** (the call stays audible) for a few seconds and transcribes locally.
/// Saves only the named report (owner-only); audio is never written. It records what the product
/// would refuse, such as an aggregate with more than one input stream, so one run answers the open questions.
/// `defaultOutput` clocks the aggregate with the default output device instead of the alert device. On the main
/// actor, where the tap's listener reports arrive, so its start and stop never race them.
@available(macOS 14.2, *)
@MainActor func meetingTapProbe() async {
    let args = CommandLine.arguments
    guard args.count == 6 || (args.count == 7 && args[6] == "defaultOutput"), let seconds = Double(args[4]) else {
        print("Usage: Within --meeting-tap-probe model-directory bundle-prefix seconds output-json [defaultOutput]"); exit(2)
    }
    let clock: AppAudioTap.OutputClock = args.count == 7 ? .defaultOutput : .systemOutput
    var report: [String: Any] = ["liveProbe": true, "bundlePrefix": args[3], "muted": false]
    let output = URL(fileURLWithPath: args[5])
    func finish(_ code: Int32) -> Never {
        _ = try? writeReport(report, to: output); exit(code)
    }
    // Sampled before the tap and again at the end, so a mute in the call between them shows in the flags.
    func flags(_ objects: [AudioObjectID]) -> [[String: Any]] {
        objects.map { object in
            ["bundleID": AppAudioTap.bundleID(of: object) ?? "",
             "runningInput": CoreAudioProperty.uint32(object, kAudioProcessPropertyIsRunningInput) == 1,
             "runningOutput": CoreAudioProperty.uint32(object, kAudioProcessPropertyIsRunningOutput) == 1]
        }
    }
    let tap = AppAudioTap()
    do {
        let objects = AppAudioTap.processObjects(bundlePrefixes: [args[3]])
        report["processes"] = flags(objects)
        guard !objects.isEmpty else { report["error"] = "no audio process for that app"; finish(1) }
        let speech = LocalSpeech()
        try await speech.prepare(directory: URL(fileURLWithPath: args[2]), manifest: try loadManifest())
        try await speech.beginStream("others")
        let counts = AppAudioTap.CallbackCounts()
        let changes = ProbeChanges()
        tap.onChange = { change, _ in changes.append(change == .lost ? "lost" : "changed") }
        let ring: AudioRing
        do { ring = try tap.start(processes: objects, mute: .unmuted, limits: .note, matching: [args[3]], clock: clock, refuseExtraInputStreams: false, counts: counts) }
        catch { recordAggregate(tap, into: &report); throw error }
        recordAggregate(tap, into: &report)
        let rate = tap.sampleRate
        let recognition = Task { await speech.consumeStream("others", ring: ring, sampleRate: rate) }
        try await Task.sleep(for: .seconds(seconds))
        report["processesAtEnd"] = flags(objects)
        report["tappedProcessRunningInputAtEnd"] = tap.isAnyTappedProcessRunningInput()
        let captured = Double(ring.samplesCaptured) / rate
        let energy = ring.meanEnergy
        tap.stop()
        let text = try await recognition.value.checkedText()
        await speech.unload()
        report["ioCallbacks"] = counts.callbacks
        report["callbacksWithoutFrames"] = counts.callbacksWithoutFrames
        report["digitallySilentCallbacks"] = counts.digitallySilentCallbacks
        report["maxBuffersPerCallback"] = counts.maxBuffers
        report["channelsPerBufferMax"] = counts.maxChannels
        report["channelsPerBufferMin"] = counts.minChannels
        report["framesDelivered"] = counts.frames
        report["listenerChanges"] = changes.all
        report["capturedSeconds"] = captured
        report["captureMeanEnergy"] = energy
        report["silent"] = energy < 0.0000002
        report["words"] = text.split(separator: " ").count
        report["transcript"] = text
        print("Meeting tap probe completed."); finish(0)
    } catch {
        tap.stop()
        // A tap failure carries only a Core Audio status or a stream count, which the owner needs to read the run.
        report["error"] = (error as? AppAudioTap.Failure).map { "\($0)" } ?? "\(type(of: error))"
        print("Meeting tap probe failed."); finish(1)
    }
}

/// Listener reports for the probe, collected on the main queue.
private final class ProbeChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
}

/// The aggregate's clock device, both output UIDs, its input streams and rates.
@available(macOS 14.2, *)
private func recordAggregate(_ tap: AppAudioTap, into report: inout [String: Any]) {
    guard let configuration = tap.configuration else { return }
    report["aggregateClockedBy"] = configuration.clock.rawValue
    report["systemOutputUID"] = configuration.systemOutputUID ?? ""
    report["defaultOutputUID"] = configuration.defaultOutputUID ?? ""
    report["streamConfigurationReadable"] = configuration.inputStreamChannels != nil
    report["aggregateInputStreams"] = configuration.inputStreamChannels?.count ?? -1
    report["aggregateInputStreamChannels"] = configuration.inputStreamChannels ?? []
    report["tapSampleRate"] = configuration.tapRate
    report["aggregateSampleRate"] = configuration.aggregateRate ?? -1
    report["productWouldRefuseInputStreams"] = configuration.inputStreamChannels?.count != 1
}

/// Developer-only: evaluates FluidAudio's true streaming models (Parakeet Unified, Nemotron) on
/// the same fixtures as the Parakeet TDT and Apple runs. Paced for latency, fast for throughput.
func streamingCandidateBenchmark() async {
    let args = CommandLine.arguments
    guard args.count == 8, ["unified", "nemotron"].contains(args[2]), let seconds = Double(args[5]) else {
        print("Usage: Within --streaming-candidate-benchmark unified|nemotron model-directory fixture-audio seconds output-json paced|fast"); exit(2)
    }
    let paced = args[7] == "paced"
    var report: [String: Any] = ["fixtureOnly": true, "candidate": args[2], "paced": paced]
    let output = URL(fileURLWithPath: args[6])
    func finish(_ code: Int32) -> Never {
        _ = try? writeReport(report, to: output); exit(code)
    }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        let directory = URL(fileURLWithPath: args[3])
        let baseline = physicalFootprintMB()
        let clock = ContinuousClock()
        let loadStart = clock.now
        let append: (AVAudioPCMBuffer) async throws -> Void
        let process: () async throws -> Void
        let partial: () async -> String
        let complete: () async throws -> String
        if args[2] == "unified" {
            let manager = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7), encoderPrecision: .int8)
            try await manager.loadModels(from: directory)
            append = { try await manager.appendAudio($0) }; process = { try await manager.processBufferedAudio() }
            partial = { await manager.getPartialTranscript() }; complete = { try await manager.finish() }
            report["configuration"] = "Parakeet Unified 0.6B int8, streaming 70/7/7 (1.12 s)"
        } else {
            let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms1120)
            try await manager.loadModels(from: directory)
            append = { try await manager.appendAudio($0) }; process = { try await manager.processBufferedAudio() }
            partial = { await manager.getPartialTranscript() }; complete = { try await manager.finish() }
            report["configuration"] = "Nemotron Speech Streaming 0.6B English, 1.12 s chunks"
        }
        let loadDuration = loadStart.duration(to: clock.now).components
        report["loadSeconds"] = Double(loadDuration.seconds) + Double(loadDuration.attoseconds) / 1e18
        report["afterLoadFootprintMB"] = physicalFootprintMB(); report["baselineFootprintMB"] = baseline

        let file = try AVAudioFile(forReading: URL(fileURLWithPath: args[4]))
        let format = file.processingFormat
        let frames = AVAudioFrameCount(min(Double(file.length), seconds * format.sampleRate))
        guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { throw SpeechFailure.format }
        try file.read(into: source, frameCount: frames)
        let block = AVAudioFrameCount(format.sampleRate / 10)
        var updates: [(wall: Double, audio: Double, chars: Int)] = []
        var lastChars = 0
        var peak = physicalFootprintMB()
        let start = clock.now
        func wall() -> Double { let c = start.duration(to: clock.now).components; return Double(c.seconds) + Double(c.attoseconds) / 1e18 }
        var offset: AVAudioFrameCount = 0
        while offset < source.frameLength {
            let count = min(block, source.frameLength - offset)
            guard let slice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw SpeechFailure.format }
            slice.frameLength = count
            for channel in 0..<Int(format.channelCount) {
                slice.floatChannelData![channel].update(from: source.floatChannelData![channel].advanced(by: Int(offset)), count: Int(count))
            }
            try await append(slice)
            try await process()
            offset += count
            let audio = Double(offset) / format.sampleRate
            let text = await partial()
            if text.count != lastChars { lastChars = text.count; updates.append((wall(), audio, text.count)) }
            if Int(offset) % Int(format.sampleRate * 5) < Int(block) { peak = max(peak, physicalFootprintMB()) }
            if paced { try await clock.sleep(until: start.advanced(by: .seconds(audio))) }
        }
        let fed = wall()
        let text = TranscriptFormatting.clean(try await complete())
        let done = wall()
        guard OfflineProbe.requestCount == 0 else { throw SpeechFailure.unexpectedNetwork }
        let audio = Double(source.frameLength) / format.sampleRate
        let total = max(1, text.count)
        let lags = updates.filter { $0.audio > 15 }.map { $0.audio - Double($0.chars) / Double(total) * audio }
        func median(_ v: [Double]) -> Double { v.isEmpty ? -1 : v.sorted()[v.count / 2] }
        func p90(_ v: [Double]) -> Double { v.isEmpty ? -1 : v.sorted()[min(v.count - 1, Int(Double(v.count) * 0.9))] }
        report["audioSeconds"] = audio; report["feedWallSeconds"] = fed; report["finishAfterInputSeconds"] = done - fed
        report["realTimeFactor"] = paced ? -1 : audio / max(done, 0.001)
        report["updates"] = updates.count
        report["firstNonEmptyTextAudioSeconds"] = updates.first { $0.chars > 0 }?.audio ?? -1
        report["estimatedShownLagSecondsMedian"] = median(lags); report["estimatedShownLagSecondsP90"] = p90(lags)
        report["peakFootprintMB"] = peak
        report["interceptedNetworkRequests"] = OfflineProbe.requestCount
        report["syntheticFixtureTranscript"] = text
        print("Streaming candidate fixture completed. No microphone was opened."); finish(0)
    } catch {
        report["error"] = "\(type(of: error))"; print("Streaming candidate fixture failed."); finish(1)
    }
}

/// Developer-only: two Parakeet Unified streaming sessions, each with its own model instance,
/// fed different fixtures concurrently. Reports both transcripts so cross-talk is detectable.
func unifiedTwoStreamFixture() async {
    let args = CommandLine.arguments
    guard args.count == 7, let seconds = Double(args[5]) else {
        print("Usage: Within --unified-two-stream-fixture model-directory fixture-a fixture-b seconds output-json"); exit(2)
    }
    var report: [String: Any] = ["fixtureOnly": true, "candidate": "Parakeet Unified 0.6B int8 70/7/7, two sessions"]
    let output = URL(fileURLWithPath: args[6])
    func finish(_ code: Int32) -> Never {
        _ = try? writeReport(report, to: output); exit(code)
    }
    do {
        URLProtocol.registerClass(OfflineProbe.self)
        let directory = URL(fileURLWithPath: args[2])
        @Sendable func session(_ path: String) async throws -> String {
            let manager = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7), encoderPrecision: .int8)
            try await manager.loadModels(from: directory)
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let format = file.processingFormat
            let frames = AVAudioFrameCount(min(Double(file.length), seconds * format.sampleRate))
            guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { throw SpeechFailure.format }
            try file.read(into: source, frameCount: frames)
            let block = AVAudioFrameCount(format.sampleRate / 10)
            var offset: AVAudioFrameCount = 0
            while offset < source.frameLength {
                let count = min(block, source.frameLength - offset)
                guard let slice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw SpeechFailure.format }
                slice.frameLength = count
                slice.floatChannelData![0].update(from: source.floatChannelData![0].advanced(by: Int(offset)), count: Int(count))
                try await manager.appendAudio(slice)
                try await manager.processBufferedAudio()
                offset += count
            }
            return TranscriptFormatting.clean(try await manager.finish())
        }
        let clock = ContinuousClock()
        let start = clock.now
        async let a = session(args[3])
        async let b = session(args[4])
        let (first, second) = try await (a, b)
        let elapsed = start.duration(to: clock.now).components
        report["wallSeconds"] = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        report["peakFootprintMB"] = physicalFootprintMB()
        report["transcriptA"] = first; report["transcriptB"] = second
        report["interceptedNetworkRequests"] = OfflineProbe.requestCount
        print("Unified two-stream fixture completed. No microphone was opened."); finish(0)
    } catch {
        report["error"] = "\(type(of: error))"; print("Unified two-stream fixture failed."); finish(1)
    }
}
