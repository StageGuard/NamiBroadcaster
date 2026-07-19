import Foundation
import AVFoundation
import CoreMedia

/// AAC-LC encoder on top of AVAudioConverter. Accepts PCM CMSampleBuffers in
/// whatever format the mic delivers (Float32/Int16, interleaved or planar) and
/// converts sample rate / channel count to the configured output.
///
/// Threading: encode/stop hop to an internal serial queue; callbacks fire on
/// that queue. Emits RAW capture-clock pts seconds — the controller rebases.
final class AACEncoder: AudioEncoding {

    var onAudioConfig: ((AudioStreamConfig) -> Void)?
    var onEncodedAudio: ((EncodedAudioFrame) -> Void)?
    var onError: ((String) -> Void)?

    private let config: AudioEncoderConfig
    private let queue = DispatchQueue(label: "me.stageguard.nami.encoder.audio")

    // Guarded by `queue`.
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var fifo: [AVAudioPCMBuffer] = []
    private var fifoFrames = 0                 // input-rate frames pending in fifo
    private var anchorSeconds: Double?         // output pts anchor, re-set on discontinuities
    private var expectedInputSeconds: Double?  // expected pts of the next input buffer
    private var producedSamples = 0            // output-rate samples emitted so far
    private var configSent = false
    private var stopped = false
    private var errorReported = false

    init(config: AudioEncoderConfig) {
        self.config = config
    }

    // MARK: - AudioEncoding

    func encode(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [weak self] in
            self?.encodeLocked(sampleBuffer)
        }
    }

    func stop() {
        queue.sync {
            guard !self.stopped else { return }
            self.stopped = true
            self.drainLocked(flush: true)
            self.converter = nil
            self.fifo = []
            self.fifoFrames = 0
        }
    }

    // MARK: - Encoding (queue)

    private func encodeLocked(_ sampleBuffer: CMSampleBuffer) {
        guard !stopped else { return }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else { return }
        var asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else {
            reportErrorOnce("Unsupported input format (not linear PCM)")
            return
        }

        let ptsSeconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if converter == nil || inputFormatChanged(asbd) {
            if converter != nil { handleDiscontinuityLocked(at: ptsSeconds) }
            guard makeConverter(inputASBD: &asbd) else { return }
        } else if let expected = expectedInputSeconds, abs(ptsSeconds - expected) > 0.1 {
            handleDiscontinuityLocked(at: ptsSeconds)
        }
        guard let inputFormat else { return }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                         frameCapacity: AVAudioFrameCount(frameCount))
        else { return }
        pcm.frameLength = AVAudioFrameCount(frameCount)

        // Copy the sample buffer's audio into the PCM buffer, mBuffers element
        // by element — the layouts match because both use the same ASBD.
        let bufferCount = max(1, Int(asbd.mChannelsPerFrame))
        let sourceList = AudioBufferList.allocate(maximumBuffers: bufferCount)
        defer { free(sourceList.unsafeMutablePointer) }
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: sourceList.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: bufferCount),
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard status == noErr, blockBuffer != nil else { return }

        let destination = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for (index, source) in sourceList.enumerated() where index < destination.count {
            guard let src = source.mData, let dst = destination[index].mData else { continue }
            memcpy(dst, src, min(Int(source.mDataByteSize), Int(destination[index].mDataByteSize)))
        }
        withExtendedLifetime(blockBuffer) {}

        if anchorSeconds == nil {
            anchorSeconds = ptsSeconds
        }
        fifo.append(pcm)
        fifoFrames += Int(pcm.frameLength)
        expectedInputSeconds = (expectedInputSeconds ?? ptsSeconds)
            + Double(frameCount) / inputFormat.sampleRate
        drainLocked(flush: false)
    }

    /// Input pts jumped (interruption, route change, format change, dropped
    /// buffers): drop stale FIFO samples, reset the converter, and re-anchor so
    /// the next packet's pts follows the new buffer, clamped to stay monotonic.
    private func handleDiscontinuityLocked(at ptsSeconds: Double) {
        fifo = []
        fifoFrames = 0
        converter?.reset()
        let nextOutputPts = (anchorSeconds ?? ptsSeconds) + Double(producedSamples) / config.sampleRate
        anchorSeconds = max(ptsSeconds, nextOutputPts) - Double(producedSamples) / config.sampleRate
        expectedInputSeconds = nil
    }

    private func inputFormatChanged(_ asbd: AudioStreamBasicDescription) -> Bool {
        guard let current = inputFormat?.streamDescription.pointee else { return true }
        return current.mSampleRate != asbd.mSampleRate
            || current.mFormatID != asbd.mFormatID
            || current.mFormatFlags != asbd.mFormatFlags
            || current.mChannelsPerFrame != asbd.mChannelsPerFrame
            || current.mBitsPerChannel != asbd.mBitsPerChannel
    }

    private func makeConverter(inputASBD asbd: inout AudioStreamBasicDescription) -> Bool {
        guard let newInputFormat = AVAudioFormat(streamDescription: &asbd) else {
            reportErrorOnce("Unsupported input PCM format")
            return false
        }
        if outputFormat == nil {
            outputFormat = AVAudioFormat(settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: config.sampleRate,
                AVNumberOfChannelsKey: config.channels,
            ])
        }
        guard let outputFormat else {
            reportErrorOnce("Failed to create AAC output format")
            return false
        }
        guard let newConverter = AVAudioConverter(from: newInputFormat, to: outputFormat) else {
            reportErrorOnce("Failed to create AAC converter")
            return false
        }
        newConverter.bitRate = config.bitrate
        inputFormat = newInputFormat
        converter = newConverter

        if !configSent {
            configSent = true
            onAudioConfig?(AudioStreamConfig(
                sampleRate: config.sampleRate,
                channelCount: config.channels,
                audioSpecificConfig: Self.audioSpecificConfig(
                    sampleRate: config.sampleRate, channels: config.channels)))
        }
        return true
    }

    // MARK: - Drain (queue)

    /// Converts FIFO'd PCM into 1024-sample AAC packets. When flushing, keeps
    /// converting (signalling end-of-stream) until the converter runs out.
    private func drainLocked(flush: Bool) {
        guard let converter, let outputFormat, let inputFormat else { return }
        // Input frames required for one 1024-sample packet at the output rate.
        let neededInputFrames = max(1, Int((1024.0 * inputFormat.sampleRate / config.sampleRate).rounded(.up)))

        var iterations = 0
        while (flush || fifoFrames >= neededInputFrames) && iterations < 512 {
            iterations += 1
            let packet = AVAudioCompressedBuffer(
                format: outputFormat, packetCapacity: 1, maximumPacketSize: 4096)
            var conversionError: NSError?
            let status = converter.convert(to: packet, error: &conversionError) { _, outStatus in
                guard !self.fifo.isEmpty else {
                    outStatus.pointee = flush ? .endOfStream : .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                let next = self.fifo.removeFirst()
                self.fifoFrames -= Int(next.frameLength)
                return next
            }
            switch status {
            case .haveData:
                emitPacket(packet)
            case .error:
                reportErrorOnce("AAC conversion failed: \(conversionError?.localizedDescription ?? "unknown error")")
                return
            default:
                return  // input ran dry / end of stream — wait for more PCM
            }
        }
    }

    private func emitPacket(_ packet: AVAudioCompressedBuffer) {
        let byteCount = Int(packet.byteLength)
        guard byteCount > 0 else { return }
        let data = Data(bytes: packet.data, count: byteCount)
        let pts = (anchorSeconds ?? 0) + Double(producedSamples) / config.sampleRate
        producedSamples += 1024  // AAC-LC: fixed 1024 output samples per packet
        onEncodedAudio?(EncodedAudioFrame(data: data, ptsSeconds: pts))
    }

    // MARK: - AudioSpecificConfig

    /// 2-byte MPEG-4 AudioSpecificConfig for AAC-LC (object type 2).
    static func audioSpecificConfig(sampleRate: Double, channels: Int) -> Data {
        let srIndex = samplingFrequencyIndex(for: sampleRate)
        let channelConfig = max(1, min(channels, 7))
        let byte0 = UInt8((2 << 3) | (srIndex >> 1))
        let byte1 = UInt8(((srIndex & 1) << 7) | (channelConfig << 3))
        return Data([byte0, byte1])
    }

    private static func samplingFrequencyIndex(for rate: Double) -> Int {
        switch Int(rate) {
        case 96000: return 0
        case 88200: return 1
        case 64000: return 2
        case 48000: return 3
        case 44100: return 4
        case 32000: return 5
        case 24000: return 6
        case 22050: return 7
        case 16000: return 8
        case 12000: return 9
        case 11025: return 10
        case 8000: return 11
        default: return 4
        }
    }

    // MARK: - Errors

    private func reportErrorOnce(_ message: String) {
        guard !errorReported else { return }
        errorReported = true
        onError?(message)
    }
}
