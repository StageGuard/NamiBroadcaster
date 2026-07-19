import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Hardware H.264/HEVC encoder on top of VTCompressionSession.
///
/// Threading: protocol methods hop to an internal serial queue that owns the
/// session. Output callbacks arrive on VideoToolbox's own thread (serialized
/// by VT) and are handled there directly; the state they touch is confined to
/// that thread. Emits RAW capture-clock timestamps — the controller rebases.
final class VideoToolboxEncoder: VideoEncoding {

    var onParameterSets: ((VideoParameterSets) -> Void)?
    var onEncodedVideo: ((EncodedVideoFrame) -> Void)?
    var onError: ((String) -> Void)?

    private let config: VideoEncoderConfig
    private let queue = DispatchQueue(label: "me.stageguard.nami.encoder.video")

    // Guarded by `queue`.
    private var session: VTCompressionSession?
    private var forceKeyframe = true          // very first frame is always a keyframe
    private var currentBitrate: Int
    private var stopped = false
    private var creationFailed = false

    // Touched only on the VT output-callback thread.
    private var publishedFormat: CMFormatDescription?
    private var nalUnitHeaderLength: Int32 = 4

    private let errorLock = NSLock()
    private var errorReported = false

    /// refcon target so the C callback never retains the encoder. The box is
    /// owned by the encoder and passed unretained; the session is completed +
    /// invalidated before the encoder (and box) can deallocate.
    private final class CallbackBox {
        weak var encoder: VideoToolboxEncoder?
    }
    private let callbackBox = CallbackBox()

    private static let outputCallback: VTCompressionOutputCallback = { refcon, _, status, infoFlags, sampleBuffer in
        guard let refcon else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
        box.encoder?.handleOutput(status: status, infoFlags: infoFlags, sampleBuffer: sampleBuffer)
    }

    init(config: VideoEncoderConfig) {
        self.config = config
        self.currentBitrate = config.bitrate
        callbackBox.encoder = self
    }

    deinit {
        // All queued closures capture self weakly, so nothing can be touching
        // encoder state once deinit runs; inline teardown is race-free.
        teardown()
    }

    // MARK: - VideoEncoding

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureSession()
        }
    }

    func encode(_ sampleBuffer: CMSampleBuffer) {
        queue.async { [weak self] in
            guard let self, !self.stopped,
                  let session = self.ensureSession(),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            var frameProperties: CFDictionary?
            if self.forceKeyframe {
                self.forceKeyframe = false
                frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            }
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: frameProperties,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil)
            if status != noErr {
                self.reportErrorOnce("Frame submission failed (\(status))")
            }
        }
    }

    func setBitrate(_ bps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.currentBitrate = bps
            if let session = self.session {
                self.applyBitrate(bps, to: session)
            }
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            self?.forceKeyframe = true
        }
    }

    func stop() {
        queue.sync { self.teardown() }
    }

    // MARK: - Session lifecycle (queue)

    private func ensureSession() -> VTCompressionSession? {
        if let session { return session }
        guard !stopped, !creationFailed else { return nil }

        let codecType: CMVideoCodecType = config.codec == .hevc
            ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width),
            height: Int32(config.height),
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.outputCallback,
            refcon: Unmanaged.passUnretained(callbackBox).toOpaque(),
            compressionSessionOut: &created)
        guard status == noErr, let newSession = created else {
            creationFailed = true
            reportErrorOnce("Failed to create compression session (\(status))")
            return nil
        }
        configure(newSession)
        VTCompressionSessionPrepareToEncodeFrames(newSession)
        session = newSession
        return newSession
    }

    private func configure(_ session: VTCompressionSession) {
        // Best effort throughout: unsupported properties are non-fatal.
        func set(_ key: CFString, _ value: CFTypeRef) {
            VTSessionSetProperty(session, key: key, value: value)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        // No B-frames, so dts == pts — the pipeline depends on this.
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            NSNumber(value: config.keyframeInterval))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval,
            NSNumber(value: max(1, Int(config.fps * config.keyframeInterval))))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: config.fps))
        applyBitrate(currentBitrate, to: session)

        switch config.codec {
        case .h264:
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        case .hevc:
            if config.hdr {
                // Capture may still deliver 8-bit; failures here are ignored.
                set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel)
                set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020)
                set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
                set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020)
            } else {
                set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
            }
        }
    }

    private func applyBitrate(_ bps: Int, to session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bps))
        if config.bitrateMode == .cbr {
            let limits: [NSNumber] = [NSNumber(value: bps / 8), NSNumber(value: 1.0)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: limits as CFArray)
        }
    }

    /// Called on `queue` (stop) or from deinit. Idempotent.
    private func teardown() {
        stopped = true
        guard let session else { return }
        self.session = nil
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    // MARK: - Output handling (VT callback thread)

    private func handleOutput(status: OSStatus, infoFlags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr else {
            reportErrorOnce("Encoding failed (\(status))")
            return
        }
        guard !infoFlags.contains(.frameDropped),
              let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        // kCMSampleAttachmentKey_NotSync absent or false ⇒ keyframe.
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        // Publish parameter sets on the first keyframe, and again only when
        // the format description actually changes.
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let changed = publishedFormat.map {
                !CMFormatDescriptionEqual(format, otherFormatDescription: $0)
            } ?? true
            if changed, let params = extractParameterSets(from: format) {
                publishedFormat = format
                onParameterSets?(params)
            }
        }

        guard var data = Self.copyContents(of: dataBuffer) else { return }
        if nalUnitHeaderLength != 4 {
            data = Self.rewriteNALPrefixes(data, headerLength: Int(nalUnitHeaderLength))
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dts = CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
        let ptsSeconds = CMTimeGetSeconds(pts)
        onEncodedVideo?(EncodedVideoFrame(
            data: data,
            ptsSeconds: ptsSeconds,
            dtsSeconds: dts.isValid ? CMTimeGetSeconds(dts) : ptsSeconds,
            isKeyframe: isKeyframe))
    }

    private func extractParameterSets(from format: CMFormatDescription) -> VideoParameterSets? {
        func parameterSet(at index: Int) -> Data? {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            var count = 0
            var nalHeaderLength: Int32 = 0
            let status: OSStatus
            if config.codec == .hevc {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLength)
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLength)
            }
            guard status == noErr, let pointer, size > 0 else { return nil }
            if nalHeaderLength > 0 { nalUnitHeaderLength = nalHeaderLength }
            return Data(bytes: pointer, count: size)
        }

        var sps: Data?
        var pps: Data?
        var vps: Data?
        switch config.codec {
        case .h264:
            sps = parameterSet(at: 0)
            pps = parameterSet(at: 1)
        case .hevc:
            vps = parameterSet(at: 0)
            sps = parameterSet(at: 1)
            pps = parameterSet(at: 2)
        }
        guard let sps, let pps else { return nil }

        var decoderConfigBox: Data?
        if let atoms = CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? NSDictionary {
            decoderConfigBox = atoms[config.codec == .hevc ? "hvcC" : "avcC"] as? Data
        }
        return VideoParameterSets(
            codec: config.codec, sps: sps, pps: pps, vps: vps, decoderConfigBox: decoderConfigBox)
    }

    // MARK: - Payload helpers

    private static func copyContents(of blockBuffer: CMBlockBuffer) -> Data? {
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferCopyDataBytes(
                blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        return status == kCMBlockBufferNoErr ? data : nil
    }

    /// VideoToolbox virtually always emits 4-byte length prefixes; if the format
    /// declares another size, rebuild the buffer with 4-byte big-endian prefixes.
    private static func rewriteNALPrefixes(_ data: Data, headerLength: Int) -> Data {
        guard headerLength > 0, headerLength != 4 else { return data }
        var out = Data(capacity: data.count + 64)
        let bytes = [UInt8](data)
        var index = 0
        while index + headerLength <= bytes.count {
            var naluLength = 0
            for i in 0..<headerLength {
                naluLength = (naluLength << 8) | Int(bytes[index + i])
            }
            index += headerLength
            guard naluLength > 0, index + naluLength <= bytes.count else { break }
            var prefix = UInt32(naluLength).bigEndian
            withUnsafeBytes(of: &prefix) { out.append(contentsOf: $0) }
            out.append(contentsOf: bytes[index..<(index + naluLength)])
            index += naluLength
        }
        return out
    }

    // MARK: - Errors

    private func reportErrorOnce(_ message: String) {
        errorLock.lock()
        let shouldFire = !errorReported
        errorReported = true
        errorLock.unlock()
        if shouldFire { onError?(message) }
    }
}
