import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreText
import UIKit

/// Simulator stand-in for the camera: draws an animated test pattern (sliding
/// SMPTE-ish bars, bouncing ball, live clock, frame counter) that visibly
/// reflects every fake camera control, and captures real mic audio via an
/// AVAudioEngine input tap (AVCaptureSession audio never delivers buffers on
/// the simulator), with a 440 Hz sine fallback if no audio arrives.
final class SyntheticCaptureSource: NSObject, CaptureService, CameraControlling {

    weak var delegate: CaptureServiceDelegate?
    var cameraControls: CameraControlling? { started ? self : nil }

    private let settings: AppSettings
    private let videoQueue = DispatchQueue(label: "me.stageguard.nami.synthetic.video")
    private let audioQueue = DispatchQueue(label: "me.stageguard.nami.synthetic.audio")

    // Main-thread lifecycle state.
    private var started = false
    private var videoTimer: DispatchSourceTimer?
    private var audioTimer: DispatchSourceTimer?
    private var audioEngine: AVAudioEngine?
    private var micFormatDesc: CMAudioFormatDescription?
    private var micBuffersSeen = false

    // videoQueue-only drawing state.
    private var frameIndex = 0
    private lazy var pixelBufferPool: CVPixelBufferPool? = {
        let size = settings.streamSize
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        return pool
    }()

    // audioQueue-only sine state.
    private var sinePhase = 0.0
    private var audioSamplesGenerated: Int64 = 0
    private var audioAnchor = CMTime.invalid
    private var audioFormatDesc: CMAudioFormatDescription?

    private let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        return formatter
    }()

    // MARK: - Fake camera state

    private let stateLock = NSLock()
    private var _state: CameraRuntimeState
    private var _onStateChange: ((CameraRuntimeState) -> Void)?

    var runtimeState: CameraRuntimeState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var onStateChange: ((CameraRuntimeState) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onStateChange }
        set { stateLock.lock(); _onStateChange = newValue; stateLock.unlock() }
    }

    init(settings: AppSettings) {
        self.settings = settings
        var s = CameraRuntimeState()
        s.position = settings.camera.initialCamera
        s.hasTorch = true
        s.minExposureBias = -2
        s.maxExposureBias = 2
        s.availableLenses = [.ultraWide, .wide, .telephoto]
        s.currentLens = settings.camera.initialCamera == .back
            ? settings.camera.backLens : settings.camera.frontLens
        s.minZoom = 1
        s.maxZoom = 8
        s.zoomFactor = 1
        s.minWBTemperature = 2500
        s.maxWBTemperature = 8000
        s.stabilization = settings.camera.stabilization
        s.supportedStabilizationModes = StabilizationSetting.allCases
        _state = s
        super.init()
    }

    deinit {
        videoTimer?.cancel()
        audioTimer?.cancel()
        stopAudioEngine()
    }

    // MARK: - CaptureService

    func start(completion: @escaping (String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else {
                    completion(nil)
                    return
                }
                AudioSessionManager.shared.activate(settings: self.settings.audio)
                self.startVideoTimer()
                self.startAudio(micAllowed: granted)
                self.started = true
                completion(nil)
            }
        }
    }

    func stop() {
        started = false
        videoTimer?.cancel()
        videoTimer = nil
        audioTimer?.cancel()
        audioTimer = nil
        stopAudioEngine()
    }

    // MARK: - CameraControlling (stored fake state; drawing reflects it)

    func switchCamera() {
        updateState { s in
            s.position = s.position == .back ? .front : .back
            s.currentLens = s.position == .back
                ? self.settings.camera.backLens : self.settings.camera.frontLens
            s.isTorchOn = false
            s.zoomFactor = 1
        }
    }

    func focus(at previewPoint: CGPoint) {
        // The simulator source has no physical lens. Keep this as a supported
        // no-op so the tap gesture and focus reticle remain testable there.
    }

    func setTorch(_ on: Bool) {
        updateState { $0.isTorchOn = on }
    }

    func setExposureBias(_ ev: Float) {
        updateState { $0.exposureBias = max($0.minExposureBias, min($0.maxExposureBias, ev)) }
    }

    func selectLens(_ lens: CameraLens) {
        updateState { $0.currentLens = lens }
    }

    func setZoom(_ factor: CGFloat, ramped: Bool) {
        updateState { $0.zoomFactor = max($0.minZoom, min($0.maxZoom, factor)) }
    }

    func setWhiteBalance(_ mode: WhiteBalanceSetting, temperature: Float) {
        updateState { s in
            s.whiteBalanceMode = mode
            s.wbTemperature = max(s.minWBTemperature, min(s.maxWBTemperature, temperature))
        }
    }

    func setStabilization(_ mode: StabilizationSetting) {
        updateState { $0.stabilization = mode }
    }

    private func updateState(_ mutate: (inout CameraRuntimeState) -> Void) {
        stateLock.lock()
        mutate(&_state)
        let snapshot = _state
        let handler = _onStateChange
        stateLock.unlock()
        handler?(snapshot)
    }

    private func stateSnapshot() -> CameraRuntimeState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    // MARK: - Video generation

    private func startVideoTimer() {
        let fps = max(1, settings.camera.frameRate.rawValue)
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.renderFrame() }
        videoTimer = timer
        timer.resume()
    }

    private func renderFrame() {
        guard let pool = pixelBufferPool else { return }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let buffer = created else { return }

        draw(into: buffer, state: stateSnapshot())

        var formatOut: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &formatOut) == noErr,
              let format = formatOut else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(settings.camera.frameRate.rawValue)),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleOut: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleOut) == noErr,
              let sample = sampleOut else { return }

        frameIndex += 1
        delegate?.captureService(self, didOutputVideo: sample)
    }

    private func draw(into buffer: CVPixelBuffer, state: CameraRuntimeState) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard let ctx = CGContext(
            data: baseAddress,
            width: w, height: h,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        let width = CGFloat(w)
        let height = CGFloat(h)
        let scale = max(0.5, width / 1280)
        ctx.textMatrix = .identity

        // Zoom scales the whole scene around the frame center.
        if state.zoomFactor > 1.001 {
            ctx.translateBy(x: width / 2, y: height / 2)
            ctx.scaleBy(x: state.zoomFactor, y: state.zoomFactor)
            ctx.translateBy(x: -width / 2, y: -height / 2)
        }

        // Background gradient: hue proves which "camera" is active;
        // torch and exposure bias lift the brightness.
        let hue: CGFloat = state.position == .back ? 0.58 : 0.83
        let lift = (state.isTorchOn ? 0.35 : 0) + CGFloat(state.exposureBias) * 0.05
        let topColor = UIColor(hue: hue, saturation: 0.70, brightness: clamp01(0.35 + lift), alpha: 1)
        let bottomColor = UIColor(hue: fmod(hue + 0.07, 1), saturation: 0.85, brightness: clamp01(0.08 + lift), alpha: 1)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
            locations: [0, 1]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        // Row of 7 SMPTE-ish bars sliding horizontally (phase = frame counter).
        let barColors: [UIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue]
        let barWidth = width / 7
        let barY = height * 0.40
        let barHeight = height * 0.16
        let slide = CGFloat((frameIndex * 3) % max(1, w))
        ctx.setAlpha(0.85)
        var barIndex = 0
        var x = slide - width
        while x < width {
            ctx.setFillColor(barColors[barIndex % 7].cgColor)
            ctx.fill(CGRect(x: x, y: barY, width: barWidth + 1, height: barHeight))
            x += barWidth
            barIndex += 1
        }
        ctx.setAlpha(1)

        // Bouncing ball.
        let fps = Double(max(1, settings.camera.frameRate.rawValue))
        let t = Double(frameIndex) / fps
        let radius = 26 * scale
        let ballX = width * 0.5 + (width * 0.5 - radius * 2) * CGFloat(sin(t * 1.1))
        let ballY = radius * 1.5 + height * 0.30 * CGFloat(abs(sin(t * 2.4)))
        ctx.setFillColor(UIColor.systemOrange.cgColor)
        ctx.fillEllipse(in: CGRect(x: ballX - radius, y: ballY - radius, width: radius * 2, height: radius * 2))

        // Text block (CG coords: y grows upward).
        drawText("Nami",
                 x: width / 2, y: height * 0.78,
                 font: UIFont.systemFont(ofSize: 58 * scale, weight: .heavy),
                 color: .white, centered: true, in: ctx)
        drawText(clockFormatter.string(from: Date()),
                 x: width / 2, y: height * 0.69,
                 font: UIFont.monospacedDigitSystemFont(ofSize: 36 * scale, weight: .semibold),
                 color: UIColor.white.withAlphaComponent(0.92), centered: true, in: ctx)

        let smallFont = UIFont.monospacedSystemFont(ofSize: 20 * scale, weight: .regular)
        let wbText = state.whiteBalanceMode == .auto ? "AWB" : "\(Int(state.wbTemperature))K"
        let status = String(
            format: "zoom %.1fx | ev %+.1f | %@ | %@ %@%@",
            Double(state.zoomFactor), Double(state.exposureBias), wbText,
            state.position.rawValue, state.currentLens.label,
            state.isTorchOn ? " | torch" : "")
        drawText(status, x: 20 * scale, y: 52 * scale, font: smallFont, color: .white, centered: false, in: ctx)
        drawText("frame \(frameIndex)", x: 20 * scale, y: 22 * scale, font: smallFont,
                 color: UIColor.white.withAlphaComponent(0.8), centered: false, in: ctx)
    }

    private func drawText(_ string: String, x: CGFloat, y: CGFloat, font: UIFont,
                          color: UIColor, centered: Bool, in ctx: CGContext) {
        // Core Text attribute keys (UIFont is toll-free bridged to CTFont).
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color.cgColor
        ]
        guard let attributed = CFAttributedStringCreate(
            kCFAllocatorDefault, string as CFString, attributes as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.textPosition = CGPoint(x: centered ? x - lineWidth / 2 : x, y: y)
        CTLineDraw(line, ctx)
    }

    private func clamp01(_ value: CGFloat) -> CGFloat {
        max(0, min(1, value))
    }

    // MARK: - Audio (real mic via AVAudioEngine when possible, sine fallback)

    private func startAudio(micAllowed: Bool) {
        guard micAllowed, startAudioEngine() else {
            startSineTimer()
            return
        }
        // Watchdog: the engine can start "successfully" yet deliver nothing
        // (headless CI, no input device). Fall back to the tone generator.
        audioQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.micBuffersSeen else { return }
            NSLog("[SyntheticCapture] no mic buffers after 2s; using 440 Hz tone")
            DispatchQueue.main.async {
                guard self.started else { return }
                self.stopAudioEngine()
                self.startSineTimer()
            }
        }
    }

    /// Returns false when the engine cannot start (no input, category issues).
    private func startAudioEngine() -> Bool {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            NSLog("[SyntheticCapture] input node has no format; using 440 Hz tone")
            return false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, when in
            self?.audioQueue.async {
                guard let self, self.started else { return }
                self.micBuffersSeen = true
                if let sampleBuffer = self.makeSampleBuffer(from: buffer, at: when) {
                    self.delegate?.captureService(self, didOutputAudio: sampleBuffer)
                }
            }
        }
        do {
            try engine.start()
            audioEngine = engine
            return true
        } catch {
            input.removeTap(onBus: 0)
            NSLog("[SyntheticCapture] engine start failed (%@); using 440 Hz tone", "\(error)")
            return false
        }
    }

    private func stopAudioEngine() {
        guard let engine = audioEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        audioEngine = nil
    }

    /// Wraps a tap PCM buffer in a CMSampleBuffer with host-clock timing.
    private func makeSampleBuffer(from buffer: AVAudioPCMBuffer, at when: AVAudioTime) -> CMSampleBuffer? {
        guard buffer.frameLength > 0 else { return nil }

        if micFormatDesc == nil ||
            CMAudioFormatDescriptionGetStreamBasicDescription(micFormatDesc!)?.pointee.mSampleRate
                != buffer.format.sampleRate {
            var desc: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: buffer.format.streamDescription,
                layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil,
                extensions: nil, formatDescriptionOut: &desc) == noErr else { return nil }
            micFormatDesc = desc
        }
        guard let format = micFormatDesc else { return nil }

        let ptsSeconds = when.isHostTimeValid
            ? AVAudioTime.seconds(forHostTime: when.hostTime)
            : CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(buffer.format.sampleRate)),
            presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: .invalid)

        var created: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: CMItemCount(buffer.frameLength),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &created) == noErr,
              let sampleBuffer = created else { return nil }

        guard CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            bufferList: buffer.mutableAudioBufferList) == noErr else { return nil }
        return sampleBuffer
    }

    private func startSineTimer() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0)
        var formatOut: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &formatOut) == noErr,
              let format = formatOut else { return }
        audioFormatDesc = format
        audioAnchor = CMClockGetTime(CMClockGetHostTimeClock())
        audioSamplesGenerated = 0
        sinePhase = 0

        let interval = 1024.0 / 48000.0
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.emitSineBuffer() }
        audioTimer = timer
        timer.resume()
    }

    private func emitSineBuffer() {
        guard let format = audioFormatDesc else { return }
        // The timer coalesces missed fires (backgrounding, stalls); re-anchor
        // when the sample clock falls too far behind the host clock.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(now, audioAnchor))
        let deficit = elapsed - Double(audioSamplesGenerated) / 48000.0
        if deficit > 0.25 {
            audioAnchor = now
            audioSamplesGenerated = 0
        }
        guard let sampleBuffer = makeSineSampleBuffer(format: format) else { return }
        delegate?.captureService(self, didOutputAudio: sampleBuffer)
    }

    private func makeSineSampleBuffer(format: CMAudioFormatDescription) -> CMSampleBuffer? {
        let sampleCount = 1024
        let sampleRate = 48000.0
        var samples = [Int16](repeating: 0, count: sampleCount)
        let step = 2.0 * Double.pi * 440.0 / sampleRate
        for i in 0..<sampleCount {
            samples[i] = Int16(sin(sinePhase) * 8191)
            sinePhase += step
        }
        sinePhase = sinePhase.truncatingRemainder(dividingBy: 2 * Double.pi)

        // Sample-count clock anchored to the host clock at start.
        let pts = CMTimeAdd(audioAnchor, CMTime(value: audioSamplesGenerated, timescale: CMTimeScale(sampleRate)))
        audioSamplesGenerated += Int64(sampleCount)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var created: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: sampleCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &created) == noErr,
              let sampleBuffer = created else { return nil }

        let status: OSStatus = samples.withUnsafeMutableBytes { raw in
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress))
            // Copies the PCM into a new block buffer owned by the sample buffer.
            return CMSampleBufferSetDataBufferFromAudioBufferList(
                sampleBuffer,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0,
                bufferList: &bufferList)
        }
        return status == noErr ? sampleBuffer : nil
    }
}
