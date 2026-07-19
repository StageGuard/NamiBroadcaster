import Foundation
import Network

/// RTMP / RTMPS publishing transport built directly on NWConnection.
/// H.264 uses classic FLV video tags; HEVC uses enhanced-RTMP v1 tags with
/// the "hvc1" fourCC; audio is AAC. All connection state lives on `queue`;
/// the public API is callable from any thread and never blocks.
final class RTMPTransport: StreamTransport {

    // MARK: - StreamTransport (thread-safe surface)

    let configID: UUID
    let name: String

    var state: TransportState { lock.withLock { _state } }

    var onStateChange: ((TransportState) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }

    init(config: ConnectionConfig, mediaInfo: StreamMediaInfo) {
        self.config = config
        self.mediaInfo = mediaInfo
        self.configID = config.id
        self.name = config.name
        self.dropThresholdBytes = max(500_000, mediaInfo.videoBitrate * 3 / 8)
    }

    func start() {
        queue.async { [weak self] in self?.performStart() }
    }

    func stop() {
        queue.async { [weak self] in self?.performStop() }
    }

    func sendVideo(_ frame: EncodedVideoFrame) {
        queue.async { [weak self] in self?.performSendVideo(frame) }
    }

    func sendAudio(_ frame: EncodedAudioFrame) {
        queue.async { [weak self] in self?.performSendAudio(frame) }
    }

    func snapshotStats() -> TransportStats {
        lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            bandwidthWindow.removeAll { now - $0.time > 2.0 }
            if let oldest = bandwidthWindow.first {
                let bytes = bandwidthWindow.reduce(0) { $0 + $1.bytes }
                stats.currentBandwidthBps = Double(bytes) * 8.0 / max(now - oldest.time, 0.25)
            } else {
                stats.currentBandwidthBps = 0
            }
            return stats
        }
    }

    // MARK: - Internal state (queue only, unless noted)

    private struct Endpoint {
        var host: String
        var port: UInt16
        var useTLS: Bool
        var app: String
        var streamKey: String
        var tcUrl: String
    }

    private let config: ConnectionConfig
    private let mediaInfo: StreamMediaInfo
    private let queue = DispatchQueue(label: "me.stageguard.nami.rtmp.transport")
    private let lock = NSLock()
    private let dropThresholdBytes: Int

    private var _state: TransportState = .idle          // guarded by lock
    private var _onStateChange: ((TransportState) -> Void)?  // guarded by lock

    private var endpoint: Endpoint?
    private var connection: NWConnection?
    private let assembler = RTMPChunkAssembler()
    private var outChunkSize = 128
    private var handshakeDone = false
    private var publishStreamId: UInt32 = 0
    private var pendingResults: [Int: ([Any?]) -> Void] = [:]
    private var timeoutWork: DispatchWorkItem?

    private var windowAckSize: UInt32 = 0
    private var totalBytesReceived: UInt64 = 0
    private var lastAcknowledged: UInt64 = 0

    private var droppingVideo = false
    private var lastVideoTimestamp: UInt32 = 0
    private var lastAudioTimestamp: UInt32 = 0

    // Guarded by lock (mutated on queue, snapshot-read from any thread).
    private var stats = TransportStats()
    private var bandwidthWindow: [(time: CFAbsoluteTime, bytes: Int)] = []

    private var isTerminal: Bool {
        switch state {
        case .failed, .disconnected: return true
        default: return false
        }
    }

    // MARK: - Lifecycle

    private func performStart() {
        guard state == .idle else { return }
        guard let ep = Self.parse(urlString: config.urlString) else {
            fail("Invalid RTMP URL: \(config.urlString)")
            return
        }
        if mediaInfo.videoParams.codec == .hevc, mediaInfo.videoParams.decoderConfigBox == nil {
            fail("HEVC over RTMP requires the encoder's hvcC configuration box")
            return
        }
        endpoint = ep
        setState(.connecting)
        armTimeout()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let parameters = ep.useTLS
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
            : NWParameters(tls: nil, tcp: tcp)
        guard let port = NWEndpoint.Port(rawValue: ep.port) else {
            fail("Invalid port \(ep.port)")
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(ep.host), port: port, using: parameters)
        connection = conn
        conn.stateUpdateHandler = { [weak self] nwState in
            guard let self else { return }
            switch nwState {
            case .ready:
                self.beginHandshake()
            case .failed(let error):
                self.fail("Connection failed: \(String(describing: error))")
            case .waiting(let error):
                // waiting == retrying (refused/unreachable); fail fast, the
                // controller owns reconnect policy.
                self.fail("Server unreachable: \(String(describing: error))")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func performStop() {
        guard !isTerminal else {
            teardownConnection()
            return
        }
        if handshakeDone, publishStreamId != 0, let ep = endpoint {
            // Best effort; the socket is closed right after (cancel flushes
            // already-queued sends gracefully).
            sendCommand("FCUnpublish", transactionId: 6, arguments: [.null, .string(ep.streamKey)])
            sendCommand("deleteStream", transactionId: 7,
                        arguments: [.null, .number(Double(publishStreamId))])
        }
        teardownConnection()
        setState(.disconnected)
    }

    /// Exactly one terminal state transition per connection.
    private func fail(_ message: String) {
        guard !isTerminal else { return }
        teardownConnection()
        setState(.failed(message))
    }

    private func teardownConnection() {
        timeoutWork?.cancel()
        timeoutWork = nil
        pendingResults.removeAll()
        connection?.cancel()
        connection = nil
    }

    private func setState(_ newState: TransportState) {
        lock.lock()
        _state = newState
        let callback = _onStateChange
        lock.unlock()
        callback?(newState)
    }

    private func armTimeout() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTerminal, self.state != .streaming else { return }
            let phase: String
            switch self.state {
            case .connecting: phase = "connecting to the server"
            case .connected: phase = "waiting for the publish acknowledgement"
            default: phase = "negotiating"
            }
            self.fail("RTMP timed out \(phase) (10s)")
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + 10, execute: work)
    }

    // MARK: - Handshake

    private func beginHandshake() {
        var c0c1 = Data(capacity: 1537)
        c0c1.append(0x03) // C0: RTMP version 3
        var c1 = [UInt8](repeating: 0, count: 1536) // 4B time = 0, 4B zeros
        for i in 8..<c1.count { c1[i] = UInt8.random(in: .min ... .max) }
        c0c1.append(contentsOf: c1)
        rawSend(c0c1)

        receiveExact(3073) { [weak self] data in // S0 + S1 + S2
            guard let self else { return }
            let version = data[data.startIndex]
            guard version == 0x03 else {
                self.fail("Unsupported RTMP handshake version \(version)")
                return
            }
            let s1 = Data(data.dropFirst(1).prefix(1536))
            self.rawSend(s1) // C2 = echo of S1 (time, time2, random)
            self.handshakeDone = true
            self.sendProtocolSetup()
            self.sendConnect()
            self.readLoop()
        }
    }

    private func receiveExact(_ count: Int, completion: @escaping (Data) -> Void) {
        guard let connection, !isTerminal else { return }
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let self, !self.isTerminal else { return }
            if let error {
                self.fail("Receive failed: \(String(describing: error))")
                return
            }
            guard let data, data.count == count else {
                self.fail("Connection closed during the RTMP handshake")
                return
            }
            completion(data)
        }
    }

    // MARK: - Connect / publish sequence

    private func sendProtocolSetup() {
        // Announce our chunk size before anything else (sent at the old size).
        writeMessage(csid: 2, typeId: RTMPMessageType.setChunkSize, streamId: 0, timestamp: 0,
                     payload: Self.u32Payload(4096))
        outChunkSize = 4096
        writeMessage(csid: 2, typeId: RTMPMessageType.windowAckSize, streamId: 0, timestamp: 0,
                     payload: Self.u32Payload(2_500_000))
    }

    private func sendConnect() {
        guard let ep = endpoint else { return }
        let commandObject: [(String, AMF0Value)] = [
            ("app", .string(ep.app)),
            ("flashVer", .string("FMLE/3.0 (compatible; Nami)")),
            ("tcUrl", .string(ep.tcUrl)),
            ("type", .string("nonprivate")),
            ("fpad", .boolean(false)),
            ("audioCodecs", .number(1024)), // SUPPORT_SND_AAC
            ("videoCodecs", .number(128)),  // SUPPORT_VID_H264
        ]
        pendingResults[1] = { [weak self] _ in self?.connectAccepted() }
        sendCommand("connect", transactionId: 1, arguments: [.object(commandObject)])
    }

    private func connectAccepted() {
        guard state == .connecting, let ep = endpoint else { return }
        setState(.connected)
        sendCommand("releaseStream", transactionId: 2, arguments: [.null, .string(ep.streamKey)])
        sendCommand("FCPublish", transactionId: 3, arguments: [.null, .string(ep.streamKey)])
        pendingResults[4] = { [weak self] values in
            guard let self else { return }
            guard values.count > 3, let sid = values[3] as? Double,
                  let streamId = UInt32(exactly: sid.rounded()) else {
                self.fail("createStream: server did not return a valid stream id")
                return
            }
            self.publishStreamId = streamId
            self.sendCommand("publish", transactionId: 5,
                             arguments: [.null, .string(ep.streamKey), .string("live")],
                             streamId: self.publishStreamId)
            // .streaming is entered on NetStream.Publish.Start (onStatus).
        }
        sendCommand("createStream", transactionId: 4, arguments: [.null])
    }

    private func beginStreaming() {
        guard state == .connected else { return }
        timeoutWork?.cancel()
        timeoutWork = nil
        lock.withLock { stats.connectedAt = Date() }
        setState(.streaming)
        sendMetadata()
        sendVideoSequenceHeader()
        sendAudioSequenceHeader()
    }

    // MARK: - Incoming messages

    private func readLoop() {
        guard let connection, !isTerminal else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isTerminal else { return }
            if let data, !data.isEmpty {
                self.totalBytesReceived &+= UInt64(data.count)
                do {
                    for message in try self.assembler.append(data) {
                        self.handleMessage(message)
                    }
                } catch {
                    self.fail("RTMP protocol error: \(error)")
                    return
                }
                self.maybeSendAcknowledgement()
                if self.isTerminal { return } // a handled message may have failed us
            }
            if let error {
                self.fail("Receive failed: \(String(describing: error))")
                return
            }
            if isComplete {
                self.fail("Server closed the connection")
                return
            }
            self.readLoop()
        }
    }

    private func handleMessage(_ message: RTMPMessage) {
        switch message.typeId {
        case RTMPMessageType.setChunkSize, RTMPMessageType.abort:
            break // already applied inside the assembler, in parse order
        case RTMPMessageType.windowAckSize:
            guard message.payload.count >= 4 else { return }
            windowAckSize = Self.readU32(message.payload)
        case RTMPMessageType.userControl:
            handleUserControl(message.payload)
        case RTMPMessageType.commandAMF0:
            handleCommand(AMF0.decode(message.payload))
        case RTMPMessageType.commandAMF3:
            // AMF3 command envelope carrying an AMF0 body (leading 0x00).
            if message.payload.first == 0x00 {
                handleCommand(AMF0.decode(message.payload.dropFirst()))
            }
        default:
            break // acknowledgement, set peer bandwidth, data, media: ignored
        }
    }

    private func handleUserControl(_ payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 2 else { return }
        let event = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        if event == 6 { // PingRequest → PingResponse echoing the payload
            var reply = Data([0x00, 0x07])
            reply.append(contentsOf: bytes.dropFirst(2))
            writeMessage(csid: 2, typeId: RTMPMessageType.userControl, streamId: 0, timestamp: 0,
                         payload: reply)
        }
    }

    private func maybeSendAcknowledgement() {
        guard windowAckSize > 0,
              totalBytesReceived &- lastAcknowledged >= UInt64(windowAckSize / 2) else { return }
        lastAcknowledged = totalBytesReceived
        writeMessage(csid: 2, typeId: RTMPMessageType.acknowledgement, streamId: 0, timestamp: 0,
                     payload: Self.u32Payload(UInt32(truncatingIfNeeded: totalBytesReceived)))
    }

    private func handleCommand(_ values: [Any?]) {
        guard !values.isEmpty, let commandName = values[0] as? String else { return }
        let rawTransactionId = (values.count > 1 ? values[1] as? Double : nil) ?? 0
        let transactionId = rawTransactionId.isFinite
            ? (Int(exactly: rawTransactionId.rounded()) ?? 0) : 0
        switch commandName {
        case "_result":
            pendingResults.removeValue(forKey: transactionId)?(values)
        case "_error":
            guard pendingResults.removeValue(forKey: transactionId) != nil else { return }
            let info = Self.firstInfoObject(values)
            let code = Self.flatten(info?["code"]) as? String ?? "unknown error"
            let description = Self.flatten(info?["description"]) as? String
            fail("Server rejected request: \(code)\(description.map { " — \($0)" } ?? "")")
        case "onStatus":
            let info = Self.firstInfoObject(values)
            guard let code = Self.flatten(info?["code"]) as? String else { return }
            handleStatusCode(code, description: Self.flatten(info?["description"]) as? String)
        default:
            break // onBWDone etc.
        }
    }

    private func handleStatusCode(_ code: String, description: String?) {
        if code == "NetStream.Publish.Start" {
            beginStreaming()
        } else if code.contains("Failed") || code.contains("Rejected") || code.contains("Denied")
                    || code.contains("BadName") || code.contains("Error") {
            fail("Publish rejected: \(code)\(description.map { " — \($0)" } ?? "")")
        }
    }

    private static func firstInfoObject(_ values: [Any?]) -> [String: Any?]? {
        for value in values.dropFirst(2) {
            if let dict = value as? [String: Any?] { return dict }
        }
        return nil
    }

    private static func flatten(_ value: Any??) -> Any? { value ?? nil }

    // MARK: - Stream headers (sent on entering .streaming, in order)

    private func sendMetadata() {
        var pairs: [(String, AMF0Value)] = [
            ("width", .number(Double(mediaInfo.width))),
            ("height", .number(Double(mediaInfo.height))),
            ("framerate", .number(mediaInfo.frameRate)),
            ("videocodecid", mediaInfo.videoParams.codec == .hevc ? .string("hvc1") : .number(7)),
            ("videodatarate", .number(Double(mediaInfo.videoBitrate) / 1000)),
        ]
        if let audio = mediaInfo.audioConfig {
            pairs.append(contentsOf: [
                ("audiocodecid", .number(10)),
                ("audiodatarate", .number(Double(mediaInfo.audioBitrate) / 1000)),
                ("audiosamplerate", .number(audio.sampleRate)),
                ("audiosamplesize", .number(16)),
                ("stereo", .boolean(audio.channelCount == 2)),
            ])
        }
        pairs.append(("encoder", .string("Nami/1.0")))
        let payload = AMF0.encode([.string("@setDataFrame"), .string("onMetaData"), .ecmaArray(pairs)])
        writeMessage(csid: 5, typeId: RTMPMessageType.dataAMF0, streamId: publishStreamId,
                     timestamp: 0, payload: payload)
    }

    private func sendVideoSequenceHeader() {
        let params = mediaInfo.videoParams
        var body: Data
        switch params.codec {
        case .h264:
            let avcc: Data
            if let box = params.decoderConfigBox {
                avcc = box
            } else {
                guard params.sps.count >= 4, !params.pps.isEmpty else {
                    fail("H.264 parameter sets too short to build avcC")
                    return
                }
                avcc = Self.buildAVCC(sps: params.sps, pps: params.pps)
            }
            body = Data([0x17, 0x00, 0x00, 0x00, 0x00]) // keyframe | AVC, seq header, cts 0
            body.append(avcc)
        case .hevc:
            guard let hvcc = params.decoderConfigBox else {
                fail("HEVC over RTMP requires the encoder's hvcC configuration box")
                return
            }
            body = Data([0x80 | (1 << 4) | 0]) // IsExHeader | keyframe | PacketTypeSequenceStart
            body.append(contentsOf: Array("hvc1".utf8))
            body.append(hvcc)
        }
        writeMessage(csid: 6, typeId: RTMPMessageType.video, streamId: publishStreamId,
                     timestamp: 0, payload: body)
    }

    private func sendAudioSequenceHeader() {
        guard let audio = mediaInfo.audioConfig else { return }
        var payload = Data([0xAF, 0x00]) // AAC, sequence header
        payload.append(audio.audioSpecificConfig)
        writeMessage(csid: 4, typeId: RTMPMessageType.audio, streamId: publishStreamId,
                     timestamp: 0, payload: payload)
    }

    private static func buildAVCC(sps: Data, pps: Data) -> Data {
        let s = [UInt8](sps), p = [UInt8](pps)
        var box = Data([0x01, s[1], s[2], s[3], 0xFF, 0xE1])
        box.append(UInt8((s.count >> 8) & 0xFF))
        box.append(UInt8(s.count & 0xFF))
        box.append(contentsOf: s)
        box.append(0x01)
        box.append(UInt8((p.count >> 8) & 0xFF))
        box.append(UInt8(p.count & 0xFF))
        box.append(contentsOf: p)
        return box
    }

    // MARK: - Media frames

    private func performSendVideo(_ frame: EncodedVideoFrame) {
        guard state == .streaming else { return }

        // Keyframe-boundary drop under backpressure. Audio is never dropped.
        let queued = lock.withLock { stats.queuedBytes }
        if !droppingVideo, queued > dropThresholdBytes { droppingVideo = true }
        if droppingVideo {
            if frame.isKeyframe, queued < dropThresholdBytes / 2 {
                droppingVideo = false
            } else {
                lock.withLock { stats.droppedVideoFrames &+= 1 }
                return
            }
        }

        var timestamp = Self.millis(frame.ptsSeconds)
        if timestamp < lastVideoTimestamp { timestamp = lastVideoTimestamp }
        lastVideoTimestamp = timestamp

        var body: Data
        switch mediaInfo.videoParams.codec {
        case .h264:
            // AVC NALU, cts 0 (B-frames disabled ⇒ dts == pts).
            body = Data([frame.isKeyframe ? 0x17 : 0x27, 0x01, 0x00, 0x00, 0x00])
        case .hevc:
            let frameType: UInt8 = frame.isKeyframe ? 1 : 2
            body = Data([0x80 | (frameType << 4) | 3]) // PacketTypeCodedFramesX, no CTS
            body.append(contentsOf: Array("hvc1".utf8))
        }
        body.append(frame.data) // already AVCC 4-byte length-prefixed
        writeMessage(csid: 6, typeId: RTMPMessageType.video, streamId: publishStreamId,
                     timestamp: timestamp, payload: body)
        lock.withLock { stats.videoFramesSent &+= 1 }
    }

    private func performSendAudio(_ frame: EncodedAudioFrame) {
        guard state == .streaming else { return }
        var timestamp = Self.millis(frame.ptsSeconds)
        if timestamp < lastAudioTimestamp { timestamp = lastAudioTimestamp }
        lastAudioTimestamp = timestamp

        var payload = Data([0xAF, 0x01]) // AAC raw access unit
        payload.append(frame.data)
        writeMessage(csid: 4, typeId: RTMPMessageType.audio, streamId: publishStreamId,
                     timestamp: timestamp, payload: payload)
        lock.withLock { stats.audioFramesSent &+= 1 }
    }

    // MARK: - Outgoing plumbing

    private func sendCommand(_ commandName: String, transactionId: Int, arguments: [AMF0Value],
                             streamId: UInt32 = 0) {
        var values: [AMF0Value] = [.string(commandName), .number(Double(transactionId))]
        values.append(contentsOf: arguments)
        writeMessage(csid: 3, typeId: RTMPMessageType.commandAMF0, streamId: streamId,
                     timestamp: 0, payload: AMF0.encode(values))
    }

    private func writeMessage(csid: UInt32, typeId: UInt8, streamId: UInt32, timestamp: UInt32,
                              payload: Data) {
        let bytes = RTMPChunkWriter.serialize(
            chunkStreamId: csid, typeId: typeId, messageStreamId: streamId,
            timestamp: timestamp, payload: payload, chunkSize: outChunkSize)
        rawSend(bytes)
    }

    private func rawSend(_ data: Data) {
        guard let connection, !data.isEmpty else { return }
        let count = data.count
        lock.withLock { stats.queuedBytes += count }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.withLock {
                self.stats.queuedBytes -= count
                if error == nil {
                    self.stats.bytesSent &+= UInt64(count)
                    let now = CFAbsoluteTimeGetCurrent()
                    self.bandwidthWindow.append((now, count))
                    self.bandwidthWindow.removeAll { now - $0.time > 4.0 }
                }
            }
            if let error {
                self.fail("Send failed: \(String(describing: error))")
            }
        })
    }

    // MARK: - Helpers

    private static func millis(_ seconds: Double) -> UInt32 {
        let ms = (seconds * 1000).rounded()
        guard ms.isFinite, ms > 0 else { return 0 }
        // RTMP timestamps wrap modulo 2^32 rather than saturating.
        return UInt32(ms.truncatingRemainder(dividingBy: 4_294_967_296))
    }

    private static func u32Payload(_ value: UInt32) -> Data {
        Data([UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
              UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func readU32(_ payload: Data) -> UInt32 {
        let b = [UInt8](payload.prefix(4))
        guard b.count == 4 else { return 0 }
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    /// rtmp://host[:port]/app[/more]/streamKey[?query] — the stream key is the
    /// last path component (query stays attached to it); everything before it
    /// is the app. A single-component path is treated OBS-style as the app
    /// with an empty stream key (MediaMTX-compatible).
    private static func parse(urlString: String) -> Endpoint? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
        guard scheme == "rtmp" || scheme == "rtmps" else { return nil }
        let useTLS = scheme == "rtmps"
        let rest = trimmed[schemeEnd.upperBound...]

        let authority: Substring
        let pathAndQuery: Substring
        if let slashIndex = rest.firstIndex(of: "/") {
            authority = rest[..<slashIndex]
            pathAndQuery = rest[rest.index(after: slashIndex)...]
        } else {
            authority = rest
            pathAndQuery = ""
        }
        guard !authority.isEmpty else { return nil }

        var host = String(authority)
        var explicitPort: UInt16?
        if host.hasPrefix("["), let closing = host.firstIndex(of: "]") { // IPv6 literal
            let afterBracket = host.index(after: closing)
            if afterBracket < host.endIndex, host[afterBracket] == ":" {
                explicitPort = UInt16(host[host.index(after: afterBracket)...])
            }
            host = String(host[host.index(after: host.startIndex)..<closing])
        } else if let colon = host.lastIndex(of: ":"),
                  let port = UInt16(host[host.index(after: colon)...]) {
            explicitPort = port
            host = String(host[..<colon])
        }
        guard !host.isEmpty else { return nil }
        let port = explicitPort ?? (useTLS ? UInt16(443) : UInt16(1935))

        let path: Substring
        let query: Substring
        if let questionMark = pathAndQuery.firstIndex(of: "?") {
            path = pathAndQuery[..<questionMark]
            query = pathAndQuery[questionMark...]
        } else {
            path = pathAndQuery
            query = ""
        }
        var components = path.split(separator: "/").map(String.init)
        let app: String
        let streamKey: String
        if components.count >= 2 {
            streamKey = components.removeLast() + query
            app = components.joined(separator: "/")
        } else if components.count == 1 {
            app = components[0] + query
            streamKey = ""
        } else {
            return nil
        }
        let tcUrl = "\(scheme)://\(authority)/\(app)"
        return Endpoint(host: host, port: port, useTLS: useTLS,
                        app: app, streamKey: streamKey, tcUrl: tcUrl)
    }
}
