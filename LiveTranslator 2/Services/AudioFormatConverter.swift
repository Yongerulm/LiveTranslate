import Foundation
import AVFoundation

/// Converts raw PCM audio buffers from the microphone format into the format
/// the OpenAI realtime endpoint expects (16-bit signed little-endian, 24 kHz,
/// mono).
///
/// Performance notes
/// -----------------
/// The previous implementation instantiated a fresh `AVAudioConverter` on every
/// buffer, which was both wasteful and prone to internal serialization stalls
/// when buffers arrived back-to-back. We now cache one converter per distinct
/// input format and protect access with a serial queue so multiple background
/// threads can call us safely.
final class AudioFormatConverter {
    static let shared = AudioFormatConverter()

    private let cacheQueue = DispatchQueue(label: "com.speechkey.audio.converter")
    private var converterCache: [ConverterCacheKey: AVAudioConverter] = [:]

    /// Optional because `AVAudioFormat(commonFormat:…)` can fail on
    /// hardware/OS combinations we can't test directly. Fail-soft:
    /// if we can't make the output format, conversion methods return
    /// nil and callers log + skip the chunk rather than crashing.
    private lazy var outputFormat: AVAudioFormat? = {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Constants.Audio.sampleRate,
            channels: Constants.Audio.channelCount,
            interleaved: false
        )
        if format == nil {
            NSLog("[SpeechKey] Could not create audio converter output format; audio capture disabled.")
        }
        return format
    }()

    private init() {}

    func convert(buffer: AVAudioPCMBuffer, from inputFormat: AVAudioFormat) -> Data? {
        guard let outputFormat = outputFormat,
              let converter = converter(for: inputFormat) else {
            return nil
        }

        // Compute a safe output capacity, accounting for any sample-rate
        // conversion ratio.
        let ratio = outputFormat.sampleRate / max(inputFormat.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var error: NSError?
        var didProvideInput = false
        let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            guard !didProvideInput else {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, convertedBuffer.frameLength > 0 else { return nil }
        guard let channelData = convertedBuffer.int16ChannelData?[0] else { return nil }

        let length = Int(convertedBuffer.frameLength * convertedBuffer.format.channelCount)
        return Data(bytes: channelData, count: length * MemoryLayout<Int16>.size)
    }

    func convert(
        pcmData: Data,
        streamDescription: AudioStreamBasicDescription,
        frameCount: Int
    ) -> Data? {
        guard frameCount > 0 else { return nil }
        var streamDescription = streamDescription
        guard let inputFormat = AVAudioFormat(streamDescription: &streamDescription) else { return nil }
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return nil
        }

        inputBuffer.frameLength = AVAudioFrameCount(frameCount)

        // Copy the raw PCM bytes into the buffer. We branch on the
        // interleaved/non-interleaved layout because AVAudioPCMBuffer surfaces
        // them differently.
        let isNonInterleaved = streamDescription.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0

        if isNonInterleaved, let channelData = inputBuffer.int16ChannelData?[0] {
            let copyCount = min(pcmData.count, frameCount * MemoryLayout<Int16>.size)
            pcmData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                channelData.withMemoryRebound(to: UInt8.self, capacity: copyCount) { destination in
                    destination.update(from: baseAddress.assumingMemoryBound(to: UInt8.self), count: copyCount)
                }
            }
        } else if let audioBufferList = inputBuffer.mutableAudioBufferList.pointee.mBuffers.mData {
            let copyCount = min(pcmData.count, Int(inputBuffer.mutableAudioBufferList.pointee.mBuffers.mDataByteSize))
            pcmData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                audioBufferList.copyMemory(from: baseAddress, byteCount: copyCount)
            }
            inputBuffer.mutableAudioBufferList.pointee.mBuffers.mDataByteSize = UInt32(copyCount)
        } else {
            return nil
        }

        return convert(buffer: inputBuffer, from: inputFormat)
    }

    /// Resample a PCM16 mono `Data` blob from one sample rate to another.
    /// Used by `GeminiRealtimeService` which expects 16 kHz input while
    /// our capture pipeline produces 24 kHz.
    func resamplePCM16Mono(_ data: Data, from sourceRate: Double, to targetRate: Double) -> Data? {
        guard sourceRate != targetRate else { return data }
        guard sourceRate > 0, targetRate > 0 else { return nil }

        // Build source format and an input buffer wrapping `data`.
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sourceRate,
            channels: 1,
            interleaved: false
        ),
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ) else {
            return nil
        }

        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let inBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let inChannel = inBuffer.int16ChannelData?[0] else {
            return nil
        }
        inBuffer.frameLength = AVAudioFrameCount(sampleCount)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            inChannel.update(from: base, count: sampleCount)
        }

        let ratio = targetRate / sourceRate
        let outCapacity = AVAudioFrameCount(Double(sampleCount) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity),
              let outChannel = outBuffer.int16ChannelData?[0] else {
            return nil
        }

        let converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        guard let converter else { return nil }

        var error: NSError?
        var didProvide = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvide = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        guard status != .error, outBuffer.frameLength > 0 else { return nil }

        let outLen = Int(outBuffer.frameLength)
        return Data(bytes: outChannel, count: outLen * MemoryLayout<Int16>.size)
    }

    private func converter(for inputFormat: AVAudioFormat) -> AVAudioConverter? {
        guard let outputFormat = outputFormat else { return nil }
        let key = ConverterCacheKey(format: inputFormat)
        return cacheQueue.sync {
            if let cached = converterCache[key] {
                return cached
            }
            guard let newConverter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                return nil
            }
            converterCache[key] = newConverter
            // Don't grow the cache without bound. Most apps will only ever see
            // a handful of input formats (built-in mic, AirPods, USB headset).
            if converterCache.count > 8 {
                if let firstKey = converterCache.keys.first(where: { $0 != key }) {
                    converterCache.removeValue(forKey: firstKey)
                }
            }
            return newConverter
        }
    }
}

private struct ConverterCacheKey: Hashable {
    let sampleRate: Double
    let channelCount: UInt32
    let commonFormat: UInt
    let isInterleaved: Bool

    init(format: AVAudioFormat) {
        self.sampleRate = format.sampleRate
        self.channelCount = format.channelCount
        self.commonFormat = format.commonFormat.rawValue
        self.isInterleaved = format.isInterleaved
    }
}
