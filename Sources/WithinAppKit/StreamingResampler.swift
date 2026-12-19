import AVFoundation
import Foundation

public enum StreamingResamplerError: Error, Equatable {
    case invalidFormat
    case conversionFailed
}

/// Persistent stateful mono Float32 → 16 kHz resampler created once per session, avoiding the
/// per-chunk `AVAudioConverter` allocation, filter transients, and `.endOfStream` flush overhead.
public final class StreamingResampler {
    private let inputRate: Double
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let ratio: Double

    public init(inputSampleRate: Double, targetSampleRate: Double = 16_000) throws {
        guard inputSampleRate >= 8_000, inputSampleRate <= 192_000,
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputSampleRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false)
        else { throw StreamingResamplerError.invalidFormat }
        self.inputRate = inputSampleRate
        self.inputFormat = input
        self.outputFormat = output
        self.ratio = targetSampleRate / inputSampleRate
        if abs(inputSampleRate - targetSampleRate) < 1.0 {
            self.converter = nil
        } else {
            guard let conv = AVAudioConverter(from: input, to: output) else { throw StreamingResamplerError.invalidFormat }
            conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            conv.primeMethod = .none
            self.converter = conv
        }
    }

    public func process(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard let converter else { return samples }
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw StreamingResamplerError.conversionFailed
        }
        inBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            inBuffer.floatChannelData![0].update(from: ptr.baseAddress!, count: samples.count)
        }
        let estimatedOut = max(64, Int(ceil(Double(samples.count) * ratio)) + 64)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(estimatedOut)) else {
            throw StreamingResamplerError.conversionFailed
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        if status == .error || error != nil { throw StreamingResamplerError.conversionFailed }
        let count = Int(outBuffer.frameLength)
        guard count > 0, let channel = outBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: count))
    }

    /// Drains all samples still inside the resampler's internal filter state at end of capture.
    public func finish() throws -> [Float] {
        guard let converter else { return [] }
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 2048) else {
            throw StreamingResamplerError.conversionFailed
        }
        var drained: [Float] = []
        for _ in 0..<32 {
            outBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if status == .error || error != nil { throw StreamingResamplerError.conversionFailed }
            let count = Int(outBuffer.frameLength)
            if count > 0, let channel = outBuffer.floatChannelData?[0] {
                drained.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            }
            if status == .endOfStream || count == 0 { break }
        }
        return drained
    }
}
