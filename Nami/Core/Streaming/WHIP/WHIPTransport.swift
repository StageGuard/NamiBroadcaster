import Foundation
import CoreMedia
import WebRTC

/// WHIP (WebRTC-HTTP Ingestion Protocol) publisher built on libwebrtc.
///
/// Unlike the RTMP/RTSP transports this is a *raw media* transport:
/// `wantsRawMedia == true`, so the controller delivers unencoded capture
/// frames through `sendRawVideo` and libwebrtc runs its own encoder plus
/// congestion control. Audio uses WebRTC's built-in microphone capture
/// (the app's AVAudioSession is already `.playAndRecord`); the app-level
/// mute toggle is mirrored onto the audio track via `setAudioEnabled`.
///
/// Transport security note: `whip://` maps to plain HTTP, which is fine for
/// loopback/simulator targets (ATS exempts localhost). Publishing to a LAN
/// host over HTTP from a real device needs an ATS exception in Info.plist —
/// prefer `whips://` (HTTPS) when the server has TLS.
final class WHIPTransport: NSObject, StreamTransport {

    // MARK: - StreamTransport surface

    let configID: UUID
    let name: String

    var state: TransportState {
        stateLock.lock(); defer { stateLock.unlock() }
        return internalState
    }
    var onStateChange: ((TransportState) -> Void)?

    var wantsRawMedia: Bool { true }

    // MARK: - Shared factory

    /// One factory (and one SSL initialization) per process.
    private static let factory: RTCPeerConnectionFactory = {
        _ = RTCInitializeSSL()
        // Manual audio: libwebrtc must never reconfigure or deactivate the
        // shared AVAudioSession — the AAC pipeline of the other transports
        // captures the same mic and owns the session via AudioSessionManager.
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.useManualAudio = true
        audioSession.isAudioEnabled = true
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    // MARK: - Immutable configuration

    private let config: ConnectionConfig
    private let mediaInfo: StreamMediaInfo
    /// whip(s):// translated to the http(s):// publish endpoint (…/whip).
    private let endpoint: URL?
    private let basicAuthorization: String?

    // MARK: - Queue-confined state (touch on `queue` only)

    private let queue = DispatchQueue(label: "me.stageguard.nami.whip.transport")
    private var peerConnection: RTCPeerConnection?
    private var videoSource: RTCVideoSource?
    private var videoTrack: RTCVideoTrack?
    private var audioTrack: RTCAudioTrack?
    private var videoSender: RTCRtpSender?
    /// Dummy capturer retained purely so frames can be injected into videoSource.
    private var dummyCapturer: RTCVideoCapturer?
    /// Latest requested audio state; may arrive before start() creates the track.
    private var audioEnabled = true
    private var stopped = false
    private var offerPosted = false
    private var awaitingGathering = false
    private var gatheringTimeoutWork: DispatchWorkItem?
    private var signalingTask: URLSessionDataTask?
    /// WHIP resource URL from the POST Location header, used for DELETE teardown.
    private var resourceURL: URL?
    private var statsTimer: DispatchSourceTimer?
    private var bandwidthSamples: [(time: CFAbsoluteTime, bytes: UInt64)] = []

    // MARK: - Cross-thread state

    private let stateLock = NSLock()
    private var internalState: TransportState = .idle

    private let statsLock = NSLock()
    private var statsValue = TransportStats()

    // MARK: - Init

    init(config: ConnectionConfig, mediaInfo: StreamMediaInfo) {
        self.config = config
        self.mediaInfo = mediaInfo
        self.configID = config.id
        self.name = config.name
        self.endpoint = Self.makeEndpoint(from: config.urlString)
        if !config.username.isEmpty {
            let token = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
            self.basicAuthorization = "Basic \(token)"
        } else {
            self.basicAuthorization = nil
        }
        super.init()
    }

    deinit {
        // Safety net for teardown without stop(): close silently, no callbacks.
        statsTimer?.cancel()
        gatheringTimeoutWork?.cancel()
        signalingTask?.cancel()
        peerConnection?.delegate = nil
        peerConnection?.close()
    }

    /// whip://host[:port]/path[?query] → http://host[:port]/path/whip[?query]
    /// (whips:// → https://). MediaMTX publishes at /<name>/whip, so the
    /// suffix is appended when missing; the query string is preserved.
    private static func makeEndpoint(from urlString: String) -> URL? {
        guard var components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              scheme == "whip" || scheme == "whips",
              components.host != nil
        else { return nil }
        components.scheme = (scheme == "whips") ? "https" : "http"
        components.user = nil
        components.password = nil
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/whip") { path += "/whip" }
        components.path = path
        return components.url
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    private func startOnQueue() {
        guard !stopped, state == .idle else { return }
        setState(.connecting)

        guard endpoint != nil else {
            finishFailed("invalid WHIP URL (want whip(s)://host[:port]/path)")
            return
        }

        let rtcConfig = RTCConfiguration()
        rtcConfig.sdpSemantics = .unifiedPlan
        rtcConfig.bundlePolicy = .maxBundle
        rtcConfig.rtcpMuxPolicy = .require
        rtcConfig.continualGatheringPolicy = .gatherOnce
        rtcConfig.iceServers = []

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let maybePC: RTCPeerConnection? = Self.factory.peerConnection(
            with: rtcConfig, constraints: constraints, delegate: self)
        guard let pc = maybePC else {
            finishFailed("could not create peer connection")
            return
        }
        peerConnection = pc

        let source = Self.factory.videoSource()
        let vTrack = Self.factory.videoTrack(with: source, trackId: "video0")
        videoSource = source
        videoTrack = vTrack
        dummyCapturer = RTCVideoCapturer(delegate: source)

        let sendOnly = RTCRtpTransceiverInit()
        sendOnly.direction = .sendOnly
        let videoTransceiver: RTCRtpTransceiver? = pc.addTransceiver(with: vTrack, init: sendOnly)
        videoSender = videoTransceiver?.sender

        // Contract: a video-only StreamMediaInfo must not declare an audio track.
        if mediaInfo.audioConfig != nil {
            let audioSource = Self.factory.audioSource(
                with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            let aTrack = Self.factory.audioTrack(with: audioSource, trackId: "audio0")
            aTrack.isEnabled = audioEnabled
            audioTrack = aTrack
            _ = pc.addTransceiver(with: aTrack, init: sendOnly)
        }

        applyVideoMaxBitrate()
        createOffer(pc)
    }

    func stop() {
        // Strong capture: the controller drops its reference right after
        // stop(), and this one-shot block must survive to send the WHIP
        // DELETE and reach .disconnected (no cycle — the block runs once).
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        setState(.disconnected)  // refused (no-op) when already .failed
        teardown(sendDelete: true)
    }

    /// Single terminal failure path; later errors after a terminal state no-op.
    private func finishFailed(_ message: String) {
        guard !stopped, setState(.failed(message)) else { return }
        // DELETE no-ops when no resource was created yet; when one was, it
        // frees the server-side session so reconnects aren't rejected.
        teardown(sendDelete: true)
    }

    /// Releases WebRTC/network resources. Idempotent; runs on `queue`.
    private func teardown(sendDelete: Bool) {
        statsTimer?.cancel()
        statsTimer = nil
        gatheringTimeoutWork?.cancel()
        gatheringTimeoutWork = nil
        awaitingGathering = false
        signalingTask?.cancel()
        signalingTask = nil

        if sendDelete, let resourceURL {
            // Best-effort WHIP teardown; the server also reaps on ICE timeout.
            var request = URLRequest(url: resourceURL)
            request.httpMethod = "DELETE"
            request.timeoutInterval = 5
            if let basicAuthorization {
                request.setValue(basicAuthorization, forHTTPHeaderField: "Authorization")
            }
            URLSession.shared.dataTask(with: request).resume()
        }
        resourceURL = nil

        if let pc = peerConnection {
            pc.delegate = nil  // no delegate callbacks during/after close
            pc.close()
        }
        peerConnection = nil
        videoSender = nil
        videoTrack = nil
        audioTrack = nil
        videoSource = nil
        dummyCapturer = nil
    }

    @discardableResult
    private func setState(_ newState: TransportState) -> Bool {
        stateLock.lock()
        switch internalState {
        case .failed, .disconnected:
            stateLock.unlock()
            return false
        default:
            internalState = newState
            stateLock.unlock()
            onStateChange?(newState)
            return true
        }
    }

    private var isTerminalNow: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if case .failed = internalState { return true }
        return internalState == .disconnected
    }

    // MARK: - SDP offer / WHIP signaling (queue)

    private func createOffer(_ pc: RTCPeerConnection) {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        pc.offer(for: constraints) { [weak self] description, error in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, !self.isTerminalNow else { return }
                if let error {
                    self.finishFailed("createOffer failed: \(error.localizedDescription)")
                    return
                }
                guard let description else {
                    self.finishFailed("createOffer produced no SDP")
                    return
                }
                #if DEBUG
                let mLines = description.sdp
                    .replacingOccurrences(of: "\r", with: "")
                    .split(separator: "\n")
                    .filter { $0.hasPrefix("m=") }
                    .joined(separator: " | ")
                NSLog("[WHIP] offer media sections: %@", mLines)
                #endif
                self.setLocalAndGather(pc, offer: description)
            }
        }
    }

    private func setLocalAndGather(_ pc: RTCPeerConnection, offer: RTCSessionDescription) {
        pc.setLocalDescription(offer) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, !self.isTerminalNow else { return }
                if let error {
                    self.finishFailed("setLocalDescription failed: \(error.localizedDescription)")
                    return
                }
                // gatherOnce + no ICE servers: host candidates only, so loopback
                // targets complete near-instantly. Cap the wait at 3s and POST
                // whatever has gathered by then.
                if pc.iceGatheringState == .complete {
                    self.postOffer()
                } else {
                    self.awaitingGathering = true
                    let work = DispatchWorkItem { [weak self] in self?.postOffer() }
                    self.gatheringTimeoutWork = work
                    self.queue.asyncAfter(deadline: .now() + 3, execute: work)
                }
            }
        }
    }

    private func postOffer() {
        guard !stopped, !isTerminalNow, !offerPosted else { return }
        offerPosted = true
        awaitingGathering = false
        gatheringTimeoutWork?.cancel()
        gatheringTimeoutWork = nil

        guard let endpoint else { return }  // validated in startOnQueue
        guard let sdp = peerConnection?.localDescription?.sdp, !sdp.isEmpty else {
            finishFailed("local SDP missing after ICE gathering")
            return
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        if let basicAuthorization {
            request.setValue(basicAuthorization, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data(sdp.utf8)

        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async { self.handleWHIPResponse(data: data, response: response, error: error) }
        }
        signalingTask = task
        task.resume()
    }

    private func handleWHIPResponse(data: Data?, response: URLResponse?, error: Error?) {
        signalingTask = nil
        guard !stopped, !isTerminalNow else { return }
        if let error {
            finishFailed("WHIP POST failed: \(error.localizedDescription)")
            return
        }
        guard let http = response as? HTTPURLResponse else {
            finishFailed("WHIP POST returned a non-HTTP response")
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finishFailed("WHIP endpoint rejected offer (HTTP \(http.statusCode))")
            return
        }
        // Expected 201 Created. Location names the WHIP resource for teardown;
        // relative values resolve against the endpoint URL.
        if let location = http.value(forHTTPHeaderField: "Location"), let endpoint {
            resourceURL = URL(string: location, relativeTo: endpoint)?.absoluteURL
        }
        guard let data, let answer = String(data: data, encoding: .utf8), !answer.isEmpty else {
            finishFailed("WHIP answer body empty (HTTP \(http.statusCode))")
            return
        }
        guard let pc = peerConnection else { return }
        pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, !self.isTerminalNow else { return }
                if let error {
                    self.finishFailed("setRemoteDescription failed: \(error.localizedDescription)")
                    return
                }
                // Negotiation can reset sender parameters; re-assert the cap.
                self.applyVideoMaxBitrate()
            }
        }
    }

    /// Caps libwebrtc's internal encoder at the configured video bitrate.
    private func applyVideoMaxBitrate() {
        guard let sender = videoSender else { return }
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { return }
        encoding.maxBitrateBps = NSNumber(value: mediaInfo.videoBitrate)
        sender.parameters = parameters
    }

    private func markStreaming() {
        guard !stopped, !isTerminalNow, state != .streaming else { return }
        statsLock.lock()
        if statsValue.connectedAt == nil { statsValue.connectedAt = Date() }
        statsLock.unlock()
        setState(.streaming)
        applyVideoMaxBitrate()
        startStatsTimer()
    }

    // MARK: - Media in

    /// Encoded frames are ignored: libwebrtc encodes the raw frames itself.
    func sendVideo(_ frame: EncodedVideoFrame) {}

    /// Encoded audio is ignored: WebRTC captures the microphone directly.
    func sendAudio(_ frame: EncodedAudioFrame) {}

    /// Raw capture frames, any thread, capture cadence. Frames injected while
    /// still `.connecting` warm up the encoder and are paced away by WebRTC.
    func sendRawVideo(_ sampleBuffer: CMSampleBuffer) {
        switch state {
        case .streaming, .connecting: break
        default: return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // RTCCVPixelBuffer supports exactly NV12 (420v/420f), BGRA and ARGB.
        // Anything else (notably 10-bit 'x420' from HDR capture) silently
        // converts into uninitialized memory in release libwebrtc — drop it.
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_32BGRA,
             kCVPixelFormatType_32ARGB:
            break
        default:
            if !loggedUnsupportedFormat {
                loggedUnsupportedFormat = true
                NSLog("[WHIP] unsupported pixel format %u (HDR capture?) — dropping frames; disable HDR Video for WHIP output", format)
            }
            return
        }

        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard seconds.isFinite else { return }
        let timeStampNs = Int64(seconds * 1_000_000_000)
        queue.async { [weak self] in
            guard let self, !self.stopped,
                  let source = self.videoSource, let capturer = self.dummyCapturer else { return }
            let frame = RTCVideoFrame(
                buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer),
                rotation: ._0,
                timeStampNs: timeStampNs)
            source.capturer(capturer, didCapture: frame)
        }
    }

    /// Set once from the capture thread; benign if raced.
    private var loggedUnsupportedFormat = false

    func setAudioEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.audioEnabled = enabled          // may arrive before start()
            self.audioTrack?.isEnabled = enabled
        }
    }

    // MARK: - Stats

    func snapshotStats() -> TransportStats {
        statsLock.lock(); defer { statsLock.unlock() }
        return statsValue
    }

    private func startStatsTimer() {
        guard statsTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.collectStatistics() }
        timer.resume()
        statsTimer = timer
    }

    private func collectStatistics() {
        guard !stopped, let pc = peerConnection else { return }
        pc.statistics { [weak self] report in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                self.ingestStatistics(report)
            }
        }
    }

    private func ingestStatistics(_ report: RTCStatisticsReport) {
        var totalBytes: UInt64 = 0
        var framesSent: UInt64 = 0
        for stat in report.statistics.values where stat.type == "outbound-rtp" {
            if let bytes = stat.values["bytesSent"] as? NSNumber {
                totalBytes += bytes.uint64Value
            }
            if let frames = stat.values["framesSent"] as? NSNumber {
                framesSent += frames.uint64Value  // present on the video stream only
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        bandwidthSamples.append((now, totalBytes))
        bandwidthSamples.removeAll { now - $0.time > 2.5 }
        var bandwidth: Double = 0
        if let oldest = bandwidthSamples.first,
           now - oldest.time > 0.25, totalBytes >= oldest.bytes {
            bandwidth = Double(totalBytes - oldest.bytes) * 8 / (now - oldest.time)
        }

        statsLock.lock()
        statsValue.bytesSent = totalBytes
        statsValue.videoFramesSent = framesSent
        statsValue.currentBandwidthBps = bandwidth
        // queuedBytes stays 0: libwebrtc manages its own pacing/congestion.
        statsLock.unlock()
    }
}

// MARK: - RTCPeerConnectionDelegate

extension WHIPTransport: RTCPeerConnectionDelegate {

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didChange newState: RTCIceGatheringState) {
        queue.async { [weak self] in
            guard let self, newState == .complete, self.awaitingGathering else { return }
            self.postOffer()
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didChange newState: RTCIceConnectionState) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            switch newState {
            case .connected, .completed:
                self.markStreaming()
            case .failed:
                self.finishFailed("ICE connection failed")
            default:
                break  // .disconnected is transient in WebRTC; ICE may recover
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didAdd stream: RTCMediaStream) {}

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didGenerate candidate: RTCIceCandidate) {}

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection,
                        didOpen dataChannel: RTCDataChannel) {}
}
