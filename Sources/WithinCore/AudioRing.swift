import WithinAudioBuffer

/// One real-time producer and one inference consumer. No allocation or locks in push.
public final class AudioRing: @unchecked Sendable {
    private let storage: OpaquePointer
    public let capacity: Int
    /// `sampleRate`, when given, sizes the speech gate's audible windows to 10 ms, so the measure doesn't depend on rate.
    public init(capacity: Int, sampleLimit: UInt64, sampleRate: Double? = nil) {
        precondition(capacity > 0 && sampleLimit > 0)
        guard let pointer = within_ring_create(capacity, sampleLimit) else { preconditionFailure("Audio buffer allocation failed") }
        storage = pointer; self.capacity = capacity
        if let sampleRate, sampleRate >= 100 { within_ring_set_audible_window(pointer, Int(sampleRate / 100)) }
    }
    deinit { within_ring_destroy(storage) }
    @discardableResult public func push(_ samples: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return status }
        return Int(within_ring_push(storage, samples, count))
    }
    public func drain(upTo count: Int) -> [Float] {
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        let read = samples.withUnsafeMutableBufferPointer { within_ring_pop(storage, $0.baseAddress!, count) }
        samples.removeSubrange(read..<samples.count)
        return samples
    }
    public func close() { within_ring_close(storage) }
    public var status: Int { Int(within_ring_status(storage)) }
    public var samplesCaptured: UInt64 { within_ring_count(storage) }
    public var pending: Int { within_ring_pending(storage) }
    public var level: Float { within_ring_level(storage) }
    public var meanEnergy: Double { within_ring_mean_energy(storage) }
    /// Samples in audible fixed windows (about -60 dBFS RMS or louder), whatever the callback size.
    public var audibleSamples: UInt64 { within_ring_active_count(storage) }
    /// Whether the capture held any speech-level sound: at least 0.2 s of audible windows (so a short quiet phrase
    /// in a long recording isn't discarded), or enough overall energy while rejecting brief single clicks/pops
    /// (`audibleSamples > 0 && < 50 ms`) without dropping steady very-quiet speech (-67 to -60 dBFS, where `audibleSamples == 0`).
    public func heardSound(sampleRate: Double) -> Bool {
        Double(audibleSamples) >= sampleRate * 0.2
            || (meanEnergy >= 0.0000002 && (audibleSamples == 0 || Double(audibleSamples) >= sampleRate * 0.05))
    }
}
