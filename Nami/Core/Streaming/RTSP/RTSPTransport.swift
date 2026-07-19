import Foundation
import Network
import CryptoKit

/// RTSP/1.0 publisher: OPTIONS → ANNOUNCE → SETUP → RECORD, then RTP
/// interleaved over the same TCP connection (record mode, MediaMTX-compatible).
/// All protocol work runs on a private serial queue; the public surface is
/// thread-safe per the StreamTransport contract.
final class RTSPTransport: StreamTransport {

    // MARK: - StreamTransport surface

    let configID: UUID
    let name: String

    var state: TransportState {
        stateLock.lock(); defer { stateLock.unlock() }
        return internalState
    }
    var onStateChange: ((TransportState) -> Void)?

    // MARK: - Immutable configuration

    private let config: ConnectionConfig
    private let mediaInfo: StreamMediaInfo
    /// Request-line URL: the configured URL with any user:pass@ removed.
    private let publishURL: String
    private let username: String?
    private let password: String?
    private let backpressureLimit: Int
    private let videoPacketizer: RTPPacketizer
    private let audioPacketizer: RTPPacketizer?

    // MARK: - Queue-confined state (touch on `queue` only)

    private let queue = DispatchQueue(label: "me.stageguard.nami.rtsp.transport")
    private var connection: NWConnection?
    private var readBuffer = Data()
    private var cseq = 0
    private var pending: [PendingRequest] = []
    private var authorization: AuthScheme = .none
    private var sessionID = ""
    private var sessionTimeout = 60
    private var keepaliveTimer: DispatchSourceTimer?
    private var keepaliveUsesOptions = false
    private var rtcpTimer: DispatchSourceTimer?
    private var connectTimeoutWork: DispatchWorkItem?
    private var stopped = false
    private var droppingVideo = false

    // MARK: - Cross-thread state

    private let stateLock = NSLock()
    private var internalState: TransportState = .idle

    private let statsLock = NSLock()
    private var statsValue = TransportStats()
    private var bandwidthSamples: [(time: CFAbsoluteTime, bytes: Int)] = []

    // MARK: - Init

    init(config: ConnectionConfig, mediaInfo: StreamMediaInfo) {
        self.config = config
        self.mediaInfo = mediaInfo
        self.configID = config.id
        self.name = config.name

        var components = URLComponents(string: config.urlString)
        let urlUser = components?.user
        let urlPassword = components?.password
        components?.user = nil
        components?.password = nil
        self.publishURL = components?.string ?? config.urlString

        if !config.username.isEmpty {
            self.username = config.username
            self.password = config.password
        } else if let urlUser, !urlUser.isEmpty {
            self.username = urlUser
            self.password = urlPassword ?? ""
        } else {
            self.username = nil
            self.password = nil
        }

        self.backpressureLimit = max(500_000, mediaInfo.videoBitrate * 3 / 8)
        self.videoPacketizer = RTPPacketizer(payloadType: 96, clockRate: 90_000)
        if let audio = mediaInfo.audioConfig {
            self.audioPacketizer = RTPPacketizer(payloadType: 97, clockRate: audio.sampleRate)
        } else {
            self.audioPacketizer = nil
        }
    }

    deinit {
        // Safety net for teardown without stop(); all cancels are thread-safe.
        keepaliveTimer?.cancel()
        rtcpTimer?.cancel()
        connectTimeoutWork?.cancel()
        connection?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    private func startOnQueue() {
        guard !stopped, state == .idle else { return }
        setState(.connecting)

        guard let url = config.url, let host = url.host,
              let kind = config.protocolKind, kind == .rtsp || kind == .rtsps else {
            finishFailed("invalid RTSP URL")
            return
        }
        let port = url.port ?? kind.defaultPort
        guard port > 0, port <= 65_535, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            finishFailed("invalid port \(port)")
            return
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let parameters: NWParameters = kind.usesTLS
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp)
            : NWParameters(tls: nil, tcp: tcp)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        connection = conn
        conn.stateUpdateHandler = { [weak self] nwState in
            self?.connectionStateChanged(nwState)
        }

        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.finishFailed("connect timeout")
        }
        connectTimeoutWork = timeoutWork
        queue.asyncAfter(deadline: .now() + 10, execute: timeoutWork)

        conn.start(queue: queue)
    }

    private func connectionStateChanged(_ nwState: NWConnection.State) {
        switch nwState {
        case .ready:
            connectTimeoutWork?.cancel()
            connectTimeoutWork = nil
            setState(.connected)
            startReceive()
            beginHandshake()
        case .failed(let error):
            finishFailed("connection failed: \(error.localizedDescription)")
        case .waiting:
            break  // bounded by the connect timeout
        default:
            break
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        rtcpTimer?.cancel()
        rtcpTimer = nil
        connectTimeoutWork?.cancel()
        connectTimeoutWork = nil
        pending.forEach { $0.timeout.cancel() }
        pending.removeAll()

        let wasStreaming = state == .streaming
        setState(.disconnected)  // no-op when already .failed

        guard let conn = connection else { return }
        connection = nil
        if wasStreaming, !sessionID.isEmpty {
            // Best-effort TEARDOWN, then cancel regardless of the outcome.
            cseq += 1
            var lines = [
                "TEARDOWN \(publishURL) RTSP/1.0",
                "CSeq: \(cseq)",
                "User-Agent: Nami/1.0",
                "Session: \(sessionID)",
            ]
            if let auth = authorizationHeader(method: "TEARDOWN", uri: publishURL) {
                lines.append("Authorization: \(auth)")
            }
            let data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() })
            queue.asyncAfter(deadline: .now() + 0.5) { conn.cancel() }
        } else {
            conn.cancel()
        }
    }

    /// Single terminal failure path; later errors after a terminal state no-op.
    private func finishFailed(_ message: String) {
        guard !stopped, setState(.failed(message)) else { return }
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        rtcpTimer?.cancel()
        rtcpTimer = nil
        connectTimeoutWork?.cancel()
        connectTimeoutWork = nil
        pending.forEach { $0.timeout.cancel() }
        pending.removeAll()
        connection?.cancel()
        connection = nil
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

    // MARK: - RTSP handshake flow

    private func beginHandshake() {
        sendRequest(method: "OPTIONS", url: publishURL) { [weak self] response in
            guard let self else { return }
            guard response.isSuccess else {
                self.finishFailed("OPTIONS rejected (\(response.statusCode))")
                return
            }
            self.sendAnnounce()
        }
    }

    private func sendAnnounce() {
        let sdp = Data(SDPBuilder.build(mediaInfo: mediaInfo).utf8)
        sendRequest(method: "ANNOUNCE", url: publishURL,
                    headers: ["Content-Type": "application/sdp"],
                    body: sdp) { [weak self] response in
            guard let self else { return }
            guard response.isSuccess else {
                self.finishFailed("ANNOUNCE rejected (\(response.statusCode))")
                return
            }
            self.sendSetupVideo()
        }
    }

    private func sendSetupVideo() {
        sendRequest(method: "SETUP", url: publishURL + "/streamid=0",
                    headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1;mode=record"]) { [weak self] response in
            guard let self else { return }
            guard response.isSuccess else {
                self.finishFailed("SETUP video rejected (\(response.statusCode))")
                return
            }
            guard self.captureSession(from: response) else {
                self.finishFailed("SETUP response missing Session")
                return
            }
            if self.mediaInfo.audioConfig != nil {
                self.sendSetupAudio()
            } else {
                self.sendRecord()
            }
        }
    }

    private func sendSetupAudio() {
        sendRequest(method: "SETUP", url: publishURL + "/streamid=1",
                    headers: [
                        "Transport": "RTP/AVP/TCP;unicast;interleaved=2-3;mode=record",
                        "Session": sessionID,
                    ]) { [weak self] response in
            guard let self else { return }
            guard response.isSuccess else {
                self.finishFailed("SETUP audio rejected (\(response.statusCode))")
                return
            }
            self.sendRecord()
        }
    }

    private func sendRecord() {
        sendRequest(method: "RECORD", url: publishURL,
                    headers: ["Range": "npt=0.000-", "Session": sessionID]) { [weak self] response in
            guard let self else { return }
            guard response.isSuccess else {
                self.finishFailed("RECORD rejected (\(response.statusCode))")
                return
            }
            self.statsLock.lock()
            self.statsValue.connectedAt = Date()
            self.statsLock.unlock()
            self.setState(.streaming)
            self.startKeepalive()
            self.startRTCPReports()
        }
    }

    private func captureSession(from response: RTSPResponse) -> Bool {
        guard let raw = response.header("Session") else { return false }
        let parts = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let id = parts.first, !id.isEmpty else { return false }
        sessionID = id
        sessionTimeout = 60
        for part in parts.dropFirst() where part.lowercased().hasPrefix("timeout=") {
            if let value = Int(part.dropFirst("timeout=".count)) { sessionTimeout = value }
        }
        return true
    }

    // MARK: - Keepalive

    private func startKeepalive() {
        keepaliveTimer?.cancel()
        let interval = max(1, min(25, sessionTimeout - 10))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in self?.sendKeepalive() }
        timer.resume()
        keepaliveTimer = timer
    }

    private func sendKeepalive() {
        guard state == .streaming else { return }
        let method = keepaliveUsesOptions ? "OPTIONS" : "GET_PARAMETER"
        sendRequest(method: method, url: publishURL,
                    headers: ["Session": sessionID]) { [weak self] response in
            guard let self else { return }
            if !self.keepaliveUsesOptions,
               response.statusCode == 405 || response.statusCode == 501 {
                self.keepaliveUsesOptions = true  // server lacks GET_PARAMETER
            }
        }
    }

    // MARK: - RTCP sender reports

    private func startRTCPReports() {
        rtcpTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3))
        timer.setEventHandler { [weak self] in self?.sendRTCPSenderReports() }
        timer.resume()
        rtcpTimer = timer
    }

    /// Periodic interleaved SRs give receivers the NTP anchor needed for A/V sync.
    private func sendRTCPSenderReports() {
        guard state == .streaming else { return }
        if videoPacketizer.packetCount > 0 {
            sendRaw(Self.interleave([videoPacketizer.makeSenderReport()], channel: 1))
        }
        if let audioPacketizer, audioPacketizer.packetCount > 0 {
            sendRaw(Self.interleave([audioPacketizer.makeSenderReport()], channel: 3))
        }
    }

    // MARK: - Request machinery

    private struct PendingRequest {
        let cseq: Int
        let method: String
        let url: String
        let headers: [String: String]
        let body: Data?
        let allowAuthRetry: Bool
        let timeout: DispatchWorkItem
        let completion: (RTSPResponse) -> Void
    }

    private func sendRequest(method: String, url: String,
                             headers: [String: String] = [:], body: Data? = nil,
                             allowAuthRetry: Bool = true,
                             completion: @escaping (RTSPResponse) -> Void) {
        guard !stopped, connection != nil else { return }
        cseq += 1
        let sequence = cseq

        var lines = [
            "\(method) \(url) RTSP/1.0",
            "CSeq: \(sequence)",
            "User-Agent: Nami/1.0",
        ]
        if let auth = authorizationHeader(method: method, uri: url) {
            lines.append("Authorization: \(auth)")
        }
        for (key, value) in headers {
            lines.append("\(key): \(value)")
        }
        if let body {
            lines.append("Content-Length: \(body.count)")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body { data.append(body) }

        let timeout = DispatchWorkItem { [weak self] in
            self?.finishFailed("\(method) timed out")
        }
        pending.append(PendingRequest(cseq: sequence, method: method, url: url,
                                      headers: headers, body: body,
                                      allowAuthRetry: allowAuthRetry,
                                      timeout: timeout, completion: completion))
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        sendRaw(data)
    }

    // MARK: - Authentication

    private enum AuthScheme {
        case none
        case basic(String)  // pre-built header value
        case digest(realm: String, nonce: String)
    }

    private func authorizationHeader(method: String, uri: String) -> String? {
        switch authorization {
        case .none:
            return nil
        case .basic(let value):
            return value
        case .digest(let realm, let nonce):
            guard let username, let password else { return nil }
            let ha1 = Self.md5Hex("\(username):\(realm):\(password)")
            let ha2 = Self.md5Hex("\(method):\(uri)")
            let response = Self.md5Hex("\(ha1):\(nonce):\(ha2)")
            return "Digest username=\"\(username)\", realm=\"\(realm)\", "
                + "nonce=\"\(nonce)\", uri=\"\(uri)\", response=\"\(response)\""
        }
    }

    private func retryWithAuthentication(request: PendingRequest, response: RTSPResponse) {
        guard let username, let password else {
            finishFailed("authentication required")
            return
        }
        let challenges = response.allHeaders("WWW-Authenticate")
        if let digest = challenges.first(where: { $0.lowercased().hasPrefix("digest") }),
           let realm = Self.authParameter(digest, "realm"),
           let nonce = Self.authParameter(digest, "nonce") {
            authorization = .digest(realm: realm, nonce: nonce)
        } else if challenges.contains(where: { $0.lowercased().hasPrefix("basic") }) {
            let token = Data("\(username):\(password)".utf8).base64EncodedString()
            authorization = .basic("Basic \(token)")
        } else {
            finishFailed("unsupported authentication scheme")
            return
        }
        sendRequest(method: request.method, url: request.url, headers: request.headers,
                    body: request.body, allowAuthRetry: false, completion: request.completion)
    }

    private static func authParameter(_ header: String, _ key: String) -> String? {
        guard let keyRange = header.range(of: "\(key)=\"", options: .caseInsensitive) else {
            return nil
        }
        let rest = header[keyRange.upperBound...]
        guard let endQuote = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<endQuote])
    }

    private static func md5Hex(_ input: String) -> String {
        Insecure.MD5.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Read loop / demux

    private func startReceive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.stopped, !self.isTerminalNow else { return }
            if let data, !data.isEmpty {
                self.readBuffer.append(data)
                self.processReadBuffer()
                if self.isTerminalNow { return }
            }
            if let error {
                self.finishFailed("read error: \(error.localizedDescription)")
                return
            }
            if isComplete {
                self.finishFailed("server closed connection")
                return
            }
            self.startReceive()
        }
    }

    /// Incoming bytes interleave $-framed binary (RTCP on channels 1/3 — parsed
    /// and discarded) with RTSP response messages.
    private func processReadBuffer() {
        while !readBuffer.isEmpty {
            let start = readBuffer.startIndex
            if readBuffer[start] == 0x24 {
                guard readBuffer.count >= 4 else { return }
                let length = Int(readBuffer[start + 2]) << 8 | Int(readBuffer[start + 3])
                let total = 4 + length
                guard readBuffer.count >= total else { return }
                consume(total)
                continue
            }
            guard let headerRange = readBuffer.range(of: Data("\r\n\r\n".utf8)) else {
                if readBuffer.count > 65_536 { finishFailed("oversized RTSP message") }
                return
            }
            guard let headerText = String(data: readBuffer[start..<headerRange.lowerBound],
                                          encoding: .utf8) else {
                finishFailed("malformed RTSP message")
                return
            }
            let (statusLine, headers) = Self.parseHead(headerText)
            let contentLength = max(0, headers
                .first { $0.name.caseInsensitiveCompare("Content-Length") == .orderedSame }
                .flatMap { Int($0.value) } ?? 0)
            let headerLength = readBuffer.distance(from: start, to: headerRange.upperBound)
            let total = headerLength + contentLength
            guard readBuffer.count >= total else { return }
            let bodyStart = headerRange.upperBound
            let body = Data(readBuffer[bodyStart..<(bodyStart + contentLength)])
            consume(total)
            handleMessage(statusLine: statusLine, headers: headers, body: body)
        }
    }

    private func consume(_ count: Int) {
        // Fresh Data keeps indices zero-based after slicing.
        readBuffer = Data(readBuffer.dropFirst(count))
    }

    private static func parseHead(_ text: String) -> (statusLine: String, headers: [(name: String, value: String)]) {
        var lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.isEmpty ? "" : lines.removeFirst()
        var headers: [(String, String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        return (statusLine, headers)
    }

    private struct RTSPResponse {
        let statusCode: Int
        let headers: [(name: String, value: String)]
        let body: Data
        var isSuccess: Bool { (200..<300).contains(statusCode) }
        func header(_ name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        func allHeaders(_ name: String) -> [String] {
            headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        }
    }

    private func handleMessage(statusLine: String, headers: [(name: String, value: String)], body: Data) {
        guard statusLine.hasPrefix("RTSP/") else { return }  // server-initiated request; ignore
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return }
        let response = RTSPResponse(statusCode: code, headers: headers, body: body)
        guard let cseqText = response.header("CSeq"),
              let responseSeq = Int(cseqText),
              let index = pending.firstIndex(where: { $0.cseq == responseSeq }) else { return }
        let request = pending.remove(at: index)
        request.timeout.cancel()

        if code == 401, request.allowAuthRetry {
            retryWithAuthentication(request: request, response: response)
        } else {
            request.completion(response)
        }
    }

    // MARK: - Media send

    func sendVideo(_ frame: EncodedVideoFrame) {
        queue.async { [weak self] in self?.sendVideoOnQueue(frame) }
    }

    private func sendVideoOnQueue(_ frame: EncodedVideoFrame) {
        guard state == .streaming else { return }

        statsLock.lock()
        let queued = statsValue.queuedBytes
        statsLock.unlock()
        if droppingVideo {
            if frame.isKeyframe, queued < backpressureLimit / 2 {
                droppingVideo = false  // resume on a clean GOP boundary
            } else {
                markVideoDropped()
                return
            }
        } else if queued > backpressureLimit {
            droppingVideo = true
            markVideoDropped()
            return
        }

        let params = mediaInfo.videoParams
        let packets: [Data]
        switch params.codec {
        case .h264:
            packets = videoPacketizer.packetsForH264(frame, sps: params.sps, pps: params.pps)
        case .hevc:
            packets = videoPacketizer.packetsForH265(frame, vps: params.vps,
                                                     sps: params.sps, pps: params.pps)
        }
        guard !packets.isEmpty else { return }
        sendRaw(Self.interleave(packets, channel: 0))
        statsLock.lock()
        statsValue.videoFramesSent += 1
        statsLock.unlock()
    }

    func sendAudio(_ frame: EncodedAudioFrame) {
        queue.async { [weak self] in self?.sendAudioOnQueue(frame) }
    }

    private func sendAudioOnQueue(_ frame: EncodedAudioFrame) {
        guard state == .streaming, let audioPacketizer else { return }
        let packets = audioPacketizer.packetsForAAC(frame)
        guard !packets.isEmpty else { return }
        sendRaw(Self.interleave(packets, channel: 2))  // audio is never dropped
        statsLock.lock()
        statsValue.audioFramesSent += 1
        statsLock.unlock()
    }

    private static func interleave(_ packets: [Data], channel: UInt8) -> Data {
        var out = Data()
        for packet in packets {
            out.append(0x24)
            out.append(channel)
            out.append(UInt8((packet.count >> 8) & 0xFF))
            out.append(UInt8(packet.count & 0xFF))
            out.append(packet)
        }
        return out
    }

    private func sendRaw(_ data: Data) {
        guard let connection, !stopped else { return }
        let count = data.count
        statsLock.lock()
        statsValue.bytesSent += UInt64(count)
        statsValue.queuedBytes += count
        statsLock.unlock()
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.statsLock.lock()
            self.statsValue.queuedBytes -= count
            let now = CFAbsoluteTimeGetCurrent()
            self.bandwidthSamples.append((now, count))
            if let first = self.bandwidthSamples.first, now - first.time > 4 {
                self.bandwidthSamples.removeAll { now - $0.time > 2.5 }
            }
            self.statsLock.unlock()
        })
    }

    private func markVideoDropped() {
        statsLock.lock()
        statsValue.droppedVideoFrames += 1
        statsLock.unlock()
    }

    // MARK: - Stats

    func snapshotStats() -> TransportStats {
        statsLock.lock(); defer { statsLock.unlock() }
        var stats = statsValue
        let now = CFAbsoluteTimeGetCurrent()
        let windowBytes = bandwidthSamples.reduce(0) { $0 + (now - $1.time <= 2 ? $1.bytes : 0) }
        stats.currentBandwidthBps = Double(windowBytes) * 8 / 2
        return stats
    }

    // MARK: - State helpers

    private var isTerminalNow: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if case .failed = internalState { return true }
        return internalState == .disconnected
    }
}
