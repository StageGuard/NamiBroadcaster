import Foundation
import Combine
import CoreMedia
import AVFoundation
import QuartzCore

/// The pipeline spine: capture → (preview, encoders) → transports.
/// UI-facing methods are main-thread; media flows on capture/encoder queues
/// and is fanned out to transports without blocking.
///
/// `Sendable` is implemented manually because this reference is intentionally
/// shared by Dispatch queues. Mutable UI state stays on the main actor; mutable
/// pipeline state stays on `pipelineQueue`.
final class BroadcastController: NSObject, ObservableObject, @unchecked Sendable {

    // MARK: - Published UI state (main thread only)

    @Published private(set) var isPreviewRunning = false
    @Published private(set) var isStreaming = false
    @Published private(set) var isAudioEnabled = true
    @Published private(set) var connectionStatuses: [ConnectionStatus] = []
    /// Linear 0...1 RMS of the (post-gain) mic signal, ~10 Hz updates.
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var streamDuration: TimeInterval = 0
    /// Encoded frames per second measured over the last stats tick.
    @Published private(set) var measuredFPS: Double = 0
    /// Current encoder target bitrate (bps) after ABR adjustments.
    @Published private(set) var currentVideoBitrate: Int = 0
    @Published private(set) var cameraState = CameraRuntimeState()
    @Published var lastError: String?

    let previewFeed = PreviewFeed()
    let settingsStore: SettingsStore
    var launchOptions = LaunchOptions()

    // MARK: - Pipeline state (touch only on pipelineQueue unless noted)

    private let pipelineQueue = DispatchQueue(label: "me.stageguard.nami.broadcast.pipeline")
    private var captureService: CaptureService?
    private var videoEncoder: VideoEncoding?
    private var audioEncoder: AudioEncoding?
    private var transports: [UUID: StreamTransport] = [:]
    private var transportConfigs: [UUID: ConnectionConfig] = [:]
    private var reconnectCounts: [UUID: Int] = [:]
    private var pendingReconnects: Set<UUID> = []

    private var streamingFlag = false          // pipeline-queue copy of isStreaming
    private var audioEnabledFlag = true        // pipeline-queue copy of isAudioEnabled
    private var activeSettings = AppSettings() // snapshot taken on the main thread
    /// Bumped on every start/stop so stale async work (reconnects) can bail.
    private var sessionGeneration = 0

    private var epochSeconds: Double = 0
    private var mediaInfo: StreamMediaInfo?
    private var videoParams: VideoParameterSets?
    private var audioConfig: AudioStreamConfig?
    private var mediaReadyWorkItem: DispatchWorkItem?
    private var encodedFrameCount = 0
    private var abr: ABRController?

    private var statsTimer: Timer?
    private var streamStartDate: Date?
    private var lastLevelPublish: CFTimeInterval = 0
    private var settingsCancellable: AnyCancellable?
    private var captureRestartWorkItem: DispatchWorkItem?

    // MARK: - Init

    @MainActor
    init(settings: SettingsStore) {
        self.settingsStore = settings
        super.init()
        self.activeSettings = settings.settings
        self.activeSettingsMainCopy = settings.settings
        self.settingsCancellable = settings.$settings
            .removeDuplicates()
            .sink { [weak self] newValue in self?.settingsDidChange(newValue) }
    }

    // MARK: - Preview lifecycle (main thread)

    @MainActor
    func startPreview() {
        guard !isPreviewRunning else { return }
        let snapshot = settingsStore.settings
        pipelineQueue.async { self.activeSettings = snapshot }

        let service = CaptureServiceFactory.make(settings: snapshot)
        service.delegate = self
        captureService = service
        service.start { [weak self] errorMessage in
            guard let self else { return }
            if let errorMessage {
                self.lastError = errorMessage
                return
            }
            self.isPreviewRunning = true
            self.attachCameraControls()
            if self.launchOptions.autoStart {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startStreaming() }
            }
        }
    }

    @MainActor
    private func attachCameraControls() {
        guard let controls = captureService?.cameraControls else { return }
        cameraState = controls.runtimeState
        controls.onStateChange = { [weak self] state in
            DispatchQueue.main.async { self?.cameraState = state }
        }
        // Apply configured initial state.
        let cam = settingsStore.settings.camera
        if cam.initialZoom > 1 { controls.setZoom(CGFloat(cam.initialZoom), ramped: false) }
        controls.setStabilization(cam.stabilization)
    }

    /// Tear down + rebuild capture (settings changes while not streaming).
    @MainActor
    private func restartCapture() {
        guard !isStreaming else { return }
        captureService?.stop()
        captureService = nil
        isPreviewRunning = false
        startPreview()
    }

    @MainActor
    private func settingsDidChange(_ newValue: AppSettings) {
        let old = activeSettingsMainCopy
        activeSettingsMainCopy = newValue
        pipelineQueue.async { self.activeSettings = newValue }

        guard Self.captureAffectingChanged(old, newValue) else { return }
        if isStreaming {
            // Applied when the stream stops (capture is never rebuilt mid-stream).
            pendingCaptureRestart = true
        } else if isPreviewRunning {
            captureRestartWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.restartCapture() }
            captureRestartWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }

    private static func captureAffectingChanged(_ a: AppSettings, _ b: AppSettings) -> Bool {
        a.camera != b.camera
            || a.audio.inputKind != b.audio.inputKind
            || a.audio.micPosition != b.audio.micPosition
            || a.audio.sampleRate != b.audio.sampleRate
            || a.audio.channels != b.audio.channels
    }

    /// Main-thread mirror used only for change detection in settingsDidChange.
    private var activeSettingsMainCopy = AppSettings()
    /// Set when capture-affecting settings change mid-stream.
    private var pendingCaptureRestart = false

    // MARK: - Streaming lifecycle (main thread)

    @MainActor
    func startStreaming() {
        guard !isStreaming else { return }
        let connections = settingsStore.enabledConnections
        guard !connections.isEmpty else {
            lastError = "No enabled connections. Add one in Settings → Connections."
            return
        }
        guard isPreviewRunning else {
            lastError = "Capture is not running yet."
            return
        }
        lastError = nil
        lastPublishedFailure = nil
        isStreaming = true
        streamStartDate = Date()
        streamDuration = 0
        let snapshot = settingsStore.settings

        pipelineQueue.async { [self] in
            activeSettings = snapshot
            streamingFlag = true
            sessionGeneration += 1
            epochSeconds = CACurrentMediaTime()
            videoParams = nil
            audioConfig = nil
            mediaInfo = nil
            encodedFrameCount = 0
            reconnectCounts = [:]
            pendingReconnects = []
            transportConfigs = Dictionary(uniqueKeysWithValues: connections.map { ($0.id, $0) })

            let size = snapshot.streamSize
            let targetBitrate = snapshot.video.resolvedBitrate(
                resolution: snapshot.camera.resolution, fps: snapshot.camera.frameRate.rawValue)
            let abrController = ABRController(mode: snapshot.video.adaptiveBitrate, targetBitrate: targetBitrate)
            abr = abrController

            let videoConfig = VideoEncoderConfig(
                width: size.width, height: size.height,
                fps: Double(snapshot.camera.frameRate.rawValue),
                bitrate: abrController.currentBitrate,
                keyframeInterval: snapshot.video.keyframeIntervalSeconds,
                codec: snapshot.video.codec,
                bitrateMode: snapshot.video.bitrateMode,
                hdr: snapshot.video.hdrVideo)
            let audioConfigIn = AudioEncoderConfig(
                sampleRate: Double(snapshot.audio.sampleRate.rawValue),
                channels: snapshot.audio.channels.rawValue,
                bitrate: snapshot.audio.bitrate.rawValue * 1000)

            let vEncoder = VideoToolboxEncoder(config: videoConfig)
            vEncoder.onParameterSets = { [weak self] params in
                self?.pipelineQueue.async { self?.handleVideoParameterSets(params) }
            }
            vEncoder.onEncodedVideo = { [weak self] frame in self?.fanOutVideo(frame) }
            vEncoder.onError = { [weak self] message in
                DispatchQueue.main.async { self?.lastError = "Video encoder: \(message)" }
            }

            let aEncoder = AACEncoder(config: audioConfigIn)
            aEncoder.onAudioConfig = { [weak self] config in
                self?.pipelineQueue.async { self?.handleAudioConfig(config) }
            }
            aEncoder.onEncodedAudio = { [weak self] frame in self?.fanOutAudio(frame) }
            aEncoder.onError = { [weak self] message in
                DispatchQueue.main.async { self?.lastError = "Audio encoder: \(message)" }
            }

            videoEncoder = vEncoder
            audioEncoder = aEncoder
            vEncoder.start()

            // If audio config never arrives (mic denied/silent), go video-only.
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.mediaReadyWorkItem = nil
                guard self.mediaInfo == nil else { return }
                self.buildMediaInfoAndStartTransports(videoOnly: true)
            }
            mediaReadyWorkItem = timeout
            pipelineQueue.asyncAfter(deadline: .now() + 2.5, execute: timeout)

            let statuses = snapshotStatusesLocked()
            DispatchQueue.main.async {
                self.currentVideoBitrate = abrController.currentBitrate
                self.publishStatuses(statuses)
            }
        }

        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.statsTick()
        }
    }

    @MainActor
    func stopStreaming() {
        guard isStreaming else { return }
        isStreaming = false
        statsTimer?.invalidate()
        statsTimer = nil
        streamStartDate = nil
        lastPublishedFailure = nil
        if pendingCaptureRestart {
            pendingCaptureRestart = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.restartCapture()
            }
        }

        pipelineQueue.async { [self] in
            streamingFlag = false
            sessionGeneration += 1
            mediaReadyWorkItem?.cancel()
            mediaReadyWorkItem = nil
            transports.values.forEach { $0.stop() }
            transports = [:]
            transportConfigs = [:]
            reconnectCounts = [:]
            pendingReconnects = []
            videoEncoder?.stop()
            audioEncoder?.stop()
            videoEncoder = nil
            audioEncoder = nil
            mediaInfo = nil
            abr = nil
            DispatchQueue.main.async {
                self.connectionStatuses = []
                self.measuredFPS = 0
                self.streamDuration = 0
            }
        }
    }

    @MainActor
    func toggleStreaming() {
        isStreaming ? stopStreaming() : startStreaming()
    }

    @MainActor
    func toggleAudio() {
        isAudioEnabled.toggle()
        let enabled = isAudioEnabled
        pipelineQueue.async {
            self.audioEnabledFlag = enabled
            // Raw-media transports (WebRTC) mute via their own track.
            self.transports.values.forEach { $0.setAudioEnabled(enabled) }
        }
        if !enabled { audioLevel = 0 }
    }

    // MARK: - Camera control passthrough (main thread)

    var cameraControls: CameraControlling? { captureService?.cameraControls }

    @MainActor func switchCamera() { cameraControls?.switchCamera() }
    @MainActor func focus(at previewPoint: CGPoint) { cameraControls?.focus(at: previewPoint) }
    @MainActor func setTorch(_ on: Bool) { cameraControls?.setTorch(on) }
    @MainActor func setExposureBias(_ ev: Float) { cameraControls?.setExposureBias(ev) }
    @MainActor func selectLens(_ lens: CameraLens) { cameraControls?.selectLens(lens) }
    @MainActor func setZoom(_ factor: CGFloat) { cameraControls?.setZoom(factor, ramped: false) }
    @MainActor func setWhiteBalance(_ mode: WhiteBalanceSetting, temperature: Float) {
        cameraControls?.setWhiteBalance(mode, temperature: temperature)
    }
    @MainActor func setStabilization(_ mode: StabilizationSetting) {
        cameraControls?.setStabilization(mode)
    }

    // MARK: - Media readiness (pipelineQueue)

    private func handleVideoParameterSets(_ params: VideoParameterSets) {
        videoParams = params
        tryBuildMediaInfo()
        // The video-only timeout may have fired before video params existed;
        // recover instead of waiting forever on audio that may never come.
        if mediaInfo == nil, mediaReadyWorkItem == nil, audioConfig == nil {
            buildMediaInfoAndStartTransports(videoOnly: true)
        }
    }

    private func handleAudioConfig(_ config: AudioStreamConfig) {
        audioConfig = config
        tryBuildMediaInfo()
    }

    private func tryBuildMediaInfo() {
        guard mediaInfo == nil, videoParams != nil, audioConfig != nil else { return }
        buildMediaInfoAndStartTransports(videoOnly: false)
    }

    private func buildMediaInfoAndStartTransports(videoOnly: Bool) {
        guard streamingFlag, mediaInfo == nil, let videoParams else { return }
        mediaReadyWorkItem?.cancel()
        mediaReadyWorkItem = nil

        let settings = activeSettings
        let size = settings.streamSize
        let info = StreamMediaInfo(
            videoParams: videoParams,
            width: size.width, height: size.height,
            frameRate: Double(settings.camera.frameRate.rawValue),
            videoBitrate: abr?.currentBitrate ?? settings.video.resolvedBitrate(
                resolution: settings.camera.resolution, fps: settings.camera.frameRate.rawValue),
            audioConfig: videoOnly ? nil : audioConfig,
            audioBitrate: settings.audio.bitrate.rawValue * 1000)
        mediaInfo = info

        for config in transportConfigs.values {
            startTransport(config: config, mediaInfo: info)
        }
        publishStatusesAsync()
    }

    private func startTransport(config: ConnectionConfig, mediaInfo: StreamMediaInfo) {
        guard let transport = TransportFactory.make(config: config, mediaInfo: mediaInfo) else {
            DispatchQueue.main.async {
                self.lastError = "Unsupported URL scheme for \(config.name). Use rtmp(s):// or rtsp(s)://."
            }
            return
        }
        transport.onStateChange = { [weak self] state in
            self?.pipelineQueue.async { self?.transportStateChanged(config.id, state: state) }
        }
        transports[config.id]?.stop()
        transports[config.id] = transport
        transport.setAudioEnabled(audioEnabledFlag)
        transport.start()
    }

    private func transportStateChanged(_ id: UUID, state: TransportState) {
        guard streamingFlag else { return }
        if state == .streaming {
            // New subscriber-side decoders need a keyframe promptly.
            videoEncoder?.requestKeyframe()
        }
        switch state {
        case .failed, .disconnected: scheduleReconnect(id)
        default: break
        }
        publishStatusesAsync()
    }

    private func scheduleReconnect(_ id: UUID) {
        guard !pendingReconnects.contains(id), let config = transportConfigs[id],
              let info = mediaInfo else { return }
        pendingReconnects.insert(id)
        let generation = sessionGeneration
        pipelineQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.streamingFlag, generation == self.sessionGeneration else { return }
            self.pendingReconnects.remove(id)
            self.reconnectCounts[id, default: 0] += 1
            self.startTransport(config: config, mediaInfo: info)
        }
    }

    // MARK: - Frame fan-out (encoder callback queues)

    private func fanOutVideo(_ frame: EncodedVideoFrame) {
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            let rebased = frame.ptsSeconds - epochSeconds
            guard rebased >= 0 else { return }
            var f = frame
            f.ptsSeconds = rebased
            f.dtsSeconds = frame.dtsSeconds - epochSeconds
            encodedFrameCount += 1
            for transport in transports.values { transport.sendVideo(f) }
        }
    }

    private func fanOutAudio(_ frame: EncodedAudioFrame) {
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            let rebased = frame.ptsSeconds - epochSeconds
            guard rebased >= 0 else { return }
            // Never send audio to transports that declared a video-only stream.
            guard mediaInfo?.audioConfig != nil else { return }
            var f = frame
            f.ptsSeconds = rebased
            for transport in transports.values { transport.sendAudio(f) }
        }
    }

    // MARK: - Stats / ABR tick (main thread timer)

    private func statsTick() {
        if let start = streamStartDate {
            let duration = Date().timeIntervalSince(start)
            DispatchQueue.main.async { self.streamDuration = duration }
        }
        pipelineQueue.async { [self] in
            let statuses = snapshotStatusesLocked()
            let fps = Double(encodedFrameCount)
            encodedFrameCount = 0

            var newBitrate: Int?
            if let abr {
                newBitrate = abr.evaluate(stats: statuses.map(\.stats))
                if let bps = newBitrate { videoEncoder?.setBitrate(bps) }
            }
            let bitrate = abr?.currentBitrate

            DispatchQueue.main.async {
                self.measuredFPS = fps
                self.publishStatuses(statuses)
                if let bitrate { self.currentVideoBitrate = bitrate }
            }
        }
    }

    /// pipelineQueue only.
    private func snapshotStatusesLocked() -> [ConnectionStatus] {
        transportConfigs.values.sorted { $0.name < $1.name }.map { config in
            let transport = transports[config.id]
            return ConnectionStatus(
                id: config.id,
                name: config.name,
                urlString: config.urlString,
                state: transport?.state ?? .connecting,
                stats: transport?.snapshotStats() ?? TransportStats(),
                reconnectCount: reconnectCounts[config.id] ?? 0)
        }
    }

    private func publishStatusesAsync() {
        let statuses = snapshotStatusesLocked()
        DispatchQueue.main.async { self.publishStatuses(statuses) }
    }

    private func publishStatuses(_ statuses: [ConnectionStatus]) {
        connectionStatuses = statuses
        // Surface a failure only when it changes, so a dismissed toast stays
        // dismissed instead of re-appearing every stats tick.
        if case .failed(let message)? = statuses.first(where: {
            if case .failed = $0.state { return true } else { return false }
        })?.state {
            if message != lastPublishedFailure {
                lastPublishedFailure = message
                lastError = message
            }
        }
    }

    /// Main-thread; the most recent failure message already surfaced as a toast.
    private var lastPublishedFailure: String?
}

// MARK: - CaptureServiceDelegate

extension BroadcastController: CaptureServiceDelegate {
    // Capture callbacks arrive on capture queues; all pipeline state
    // (flags, encoder references, settings snapshot) is owned by
    // pipelineQueue, so hop before touching any of it.

    func captureService(_ service: CaptureService, didOutputVideo sampleBuffer: CMSampleBuffer) {
        previewFeed.enqueue(sampleBuffer)
        pipelineQueue.async { [weak self] in
            guard let self, self.streamingFlag else { return }
            self.videoEncoder?.encode(sampleBuffer)
            for transport in self.transports.values where transport.wantsRawMedia {
                transport.sendRawVideo(sampleBuffer)
            }
        }
    }

    func captureService(_ service: CaptureService, didOutputAudio sampleBuffer: CMSampleBuffer) {
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            let muted = !self.audioEnabledFlag
            let gain = Float(self.activeSettings.audio.inputGain)
            let level = AudioBufferProcessor.processInPlace(sampleBuffer, gain: muted ? 0 : gain)

            let now = CACurrentMediaTime()
            if now - self.lastLevelPublish > 0.1 {
                self.lastLevelPublish = now
                let value = muted ? 0 : (level ?? 0)
                DispatchQueue.main.async { self.audioLevel = value }
            }
            // If muting failed to zero the samples, drop the buffer rather
            // than leak live audio the user believes is muted.
            if muted, level == nil { return }
            if self.streamingFlag { self.audioEncoder?.encode(sampleBuffer) }
        }
    }

    func captureService(_ service: CaptureService, didFail message: String) {
        DispatchQueue.main.async { self.lastError = message }
    }
}

// MARK: - Audio gain / mute / level

enum AudioBufferProcessor {
    /// Applies linear gain in place (0 == mute) and returns the RMS level 0...1,
    /// or nil when the buffer could not be processed (samples untouched).
    /// Supports Float32 and Int16 PCM, interleaved or planar.
    static func processInPlace(_ sampleBuffer: CMSampleBuffer, gain: Float) -> Float? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee
        else { return nil }

        // Planar PCM needs one AudioBuffer entry per channel.
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bufferCount = isNonInterleaved ? max(1, Int(asbd.mChannelsPerFrame)) : 1
        let bufferList = AudioBufferList.allocate(maximumBuffers: bufferCount)
        defer { free(bufferList.unsafeMutablePointer) }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: bufferCount),
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        var sumSquares: Float = 0
        var sampleCount = 0

        for buffer in bufferList {
            guard let data = buffer.mData else { continue }
            if isFloat, asbd.mBitsPerChannel == 32 {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size
                let samples = data.bindMemory(to: Float32.self, capacity: count)
                for i in 0..<count {
                    let value = samples[i] * gain
                    samples[i] = max(-1, min(1, value))
                    sumSquares += samples[i] * samples[i]
                }
                sampleCount += count
            } else if asbd.mBitsPerChannel == 16 {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                let samples = data.bindMemory(to: Int16.self, capacity: count)
                for i in 0..<count {
                    let scaled = Float(samples[i]) * gain
                    let clamped = max(Float(Int16.min), min(Float(Int16.max), scaled))
                    samples[i] = Int16(clamped)
                    let norm = clamped / Float(Int16.max)
                    sumSquares += norm * norm
                }
                sampleCount += count
            }
        }
        guard sampleCount > 0 else { return nil }
        return min(1, sqrt(sumSquares / Float(sampleCount)) * 2)
    }
}

// MARK: - Adaptive bitrate

/// Adaptive bitrate controller. Congestion signal: any transport holding more than ~1s of
/// video in its send queue, or measured bandwidth well under the current rate.
final class ABRController {
    let mode: AdaptiveBitrateMode
    let targetBitrate: Int
    private(set) var currentBitrate: Int
    private var minBitrate: Int { max(200_000, targetBitrate / 10) }

    private var ticksSinceChange = 0
    private var cleanTicks = 0

    init(mode: AdaptiveBitrateMode, targetBitrate: Int) {
        self.mode = mode
        self.targetBitrate = targetBitrate
        switch mode {
        case .off, .logarithmicDescend: currentBitrate = targetBitrate
        case .ladderAscend: currentBitrate = max(targetBitrate / 2, 200_000)
        case .hybrid: currentBitrate = max(targetBitrate * 7 / 10, 200_000)
        }
    }

    /// Called once per second. Returns a new bitrate when it should change.
    func evaluate(stats: [TransportStats]) -> Int? {
        guard mode != .off else { return nil }
        ticksSinceChange += 1
        let congested = stats.contains { Double($0.queuedBytes) > Double(currentBitrate) / 8.0 }
        if congested { cleanTicks = 0 } else { cleanTicks += 1 }

        switch mode {
        case .off:
            return nil
        case .logarithmicDescend:
            if congested, ticksSinceChange >= 3 {
                return change(to: max(minBitrate, Int(Double(currentBitrate) * 0.6)))
            }
            if cleanTicks >= 15, currentBitrate < targetBitrate {
                return change(to: min(targetBitrate, Int(Double(currentBitrate) * 1.1)))
            }
        case .ladderAscend:
            if congested, ticksSinceChange >= 3 {
                return change(to: max(minBitrate, Int(Double(currentBitrate) * 0.8)))
            }
            if cleanTicks >= 5, currentBitrate < targetBitrate {
                return change(to: min(targetBitrate, Int(Double(currentBitrate) * 1.15)))
            }
        case .hybrid:
            if congested, ticksSinceChange >= 3 {
                return change(to: max(minBitrate, Int(Double(currentBitrate) * 0.6)))
            }
            if cleanTicks >= 5, currentBitrate < targetBitrate {
                return change(to: min(targetBitrate, Int(Double(currentBitrate) * 1.15)))
            }
        }
        return nil
    }

    private func change(to bitrate: Int) -> Int {
        currentBitrate = bitrate
        ticksSinceChange = 0
        cleanTicks = 0
        return bitrate
    }
}
