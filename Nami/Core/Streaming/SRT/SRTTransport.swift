import Foundation
import libsrt

/// SRT publisher (caller mode, live transtype): connects to an SRT listener
/// (MediaMTX-compatible) and ships MPEG-TS produced by `MPEGTSMuxer` in
/// 1316-byte payloads (7 TS packets per SRT message).
/// All libsrt calls run on a private serial queue; the public surface is
/// thread-safe per the StreamTransport contract.
final class SRTTransport: StreamTransport {

    // MARK: - Global library lifetime

    /// srt_startup() exactly once per process. Deliberately never paired with
    /// srt_cleanup(): other SRT transports may still be live when one stops.
    private static let libraryReady: Bool = {
        srt_startup()
        return true
    }()

    /// Mirror of SRT_INVALID_SOCK / SRT_ERROR (both -1 in libsrt).
    private static let invalidSocket: SRTSOCKET = -1
    private static let errorResult: Int32 = -1
    /// SRT live-mode payload size: 7 x 188-byte TS packets.
    private static let chunkSize = 1316
    private static let defaultLatencyMs: Int32 = 120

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
    /// Queue-confined after init; refined once the URL's ?latency= is known.
    private var backpressureLimit: Int

    // MARK: - Queue-confined state (touch on `queue` only)

    private let queue = DispatchQueue(label: "me.stageguard.nami.srt.transport")
    private var socket: SRTSOCKET = SRTTransport.invalidSocket
    private let muxer: MPEGTSMuxer
    /// Muxed TS bytes not yet sent; always shorter than one 1316-byte chunk
    /// after a successful flush.
    private var pendingBuffer = Data()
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
        self.backpressureLimit = Self.dropThreshold(mediaInfo: mediaInfo,
                                                    latencyMs: Self.defaultLatencyMs)
        self.muxer = MPEGTSMuxer(videoParams: mediaInfo.videoParams,
                                 audioConfig: mediaInfo.audioConfig)
    }

    /// App-level video dropping must engage BEFORE libsrt's sender-side
    /// too-late packet drop, whose buffer timespan is capped at
    /// max(latency, 1s) — otherwise libsrt discards TS packets mid-GOP and
    /// the clean keyframe-boundary policy (and its stats) never runs.
    /// Threshold: half the TLPKTDROP window's worth of total mux output.
    private static func dropThreshold(mediaInfo: StreamMediaInfo, latencyMs: Int32) -> Int {
        let windowSeconds = Double(max(1000, latencyMs)) / 1000.0
        let muxBytesPerSecond = Double(mediaInfo.videoBitrate + mediaInfo.audioBitrate) * 1.1 / 8.0
        return max(96_000, Int(0.5 * windowSeconds * muxBytesPerSecond))
    }

    deinit {
        // Safety net for teardown without stop(); srt_close is thread-safe
        // and no queued work can still be running once deinit is reached.
        if socket != Self.invalidSocket {
            srt_close(socket)
        }
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    private func startOnQueue() {
        guard !stopped, state == .idle else { return }
        setState(.connecting)

        guard let target = Self.parseTarget(config) else {
            finishFailed("invalid SRT URL")
            return
        }
        backpressureLimit = Self.dropThreshold(mediaInfo: mediaInfo, latencyMs: target.latencyMs)
        _ = Self.libraryReady

        let addresses = Self.resolveAll(host: target.host, port: target.port)
        guard !addresses.isEmpty else {
            finishFailed("cannot resolve host \(target.host)")
            return
        }

        // An SRT socket cannot retry srt_connect — each address attempt needs
        // a fresh, freshly-configured socket.
        var lastError = "no usable address"
        var connected = false
        for address in addresses {
            guard !stopped else { return }
            let sock = srt_create_socket()
            guard sock != Self.invalidSocket else {
                lastError = "srt_create_socket: \(Self.lastErrorString())"
                continue
            }
            socket = sock
            guard configureSocket(target: target, errorOut: &lastError) else {
                closeSocketOnQueue()
                continue
            }
            let result = address.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return Self.errorResult }
                return srt_connect(sock, base.assumingMemoryBound(to: sockaddr.self),
                                   Int32(address.count))
            }
            if result != Self.errorResult {
                connected = true
                break
            }
            lastError = "connect failed: \(Self.lastErrorString())"
            closeSocketOnQueue()
        }
        guard connected else {
            finishFailed(lastError)
            return
        }

        statsLock.lock()
        statsValue.connectedAt = Date()
        statsLock.unlock()
        // Streaming right away: the controller reacts by requesting a
        // keyframe, so PAT/PMT + parameter-set-led keyframe lead the stream.
        setState(.streaming)
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        setState(.disconnected)  // no-op when already .failed
        closeSocketOnQueue()
        pendingBuffer.removeAll()
    }

    /// Single terminal failure path; later errors after a terminal state no-op.
    private func finishFailed(_ message: String) {
        guard !stopped, setState(.failed(message)) else { return }
        closeSocketOnQueue()
        pendingBuffer.removeAll()
    }

    private func closeSocketOnQueue() {
        guard socket != Self.invalidSocket else { return }
        srt_close(socket)
        socket = Self.invalidSocket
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

    // MARK: - URL parsing

    private struct Target {
        var host: String
        var port: Int
        var streamID: String?
        var passphrase: String?
        var latencyMs: Int32
    }

    /// srt://host:port?streamid=...&passphrase=...&latency=ms
    /// Without an explicit streamid the path becomes "publish:<path>"
    /// (MediaMTX publish convention). Default port 8890.
    private static func parseTarget(_ config: ConnectionConfig) -> Target? {
        guard config.protocolKind == .srt,
              let components = URLComponents(string: config.urlString),
              let host = components.host, !host.isEmpty else { return nil }
        let port = components.port ?? StreamProtocolKind.srt.defaultPort
        guard (1...65_535).contains(port) else { return nil }

        var streamID: String?
        var passphrase: String?
        var latency = defaultLatencyMs
        for item in components.queryItems ?? [] {
            guard var value = item.value, !value.isEmpty || item.name.lowercased() == "streamid"
            else { continue }
            switch item.name.lowercased() {
            case "streamid":
                // SRT access-control streamids start with "#!::…"; RFC 3986
                // parsing strips everything from '#' into the fragment, so
                // reattach it (streamid must be the last query item then).
                if let fragment = components.fragment {
                    value += "#\(fragment)"
                }
                if !value.isEmpty { streamID = value }
            case "passphrase": passphrase = value
            case "latency": latency = Int32(value) ?? latency
            default: break
            }
        }
        if streamID == nil {
            let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !path.isEmpty { streamID = "publish:\(path)" }
        }
        return Target(host: host, port: port, streamID: streamID,
                      passphrase: passphrase, latencyMs: max(0, latency))
    }

    // MARK: - libsrt helpers (queue-confined)

    private func setOption(_ option: SRT_SOCKOPT, utf8 value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty else { return true }
        return bytes.withUnsafeBufferPointer { buffer in
            srt_setsockflag(socket, option, buffer.baseAddress, Int32(buffer.count))
                != Self.errorResult
        }
    }

    private func setOption(_ option: SRT_SOCKOPT, int32 value: Int32) -> Bool {
        var v = value
        return srt_setsockflag(socket, option, &v, Int32(MemoryLayout<Int32>.size))
            != Self.errorResult
    }

    private static func lastErrorString() -> String {
        guard let cString = srt_getlasterror_str() else { return "unknown error" }
        return String(cString: cString)
    }

    /// Applies pre-connect options to `socket`. Live transtype is the default.
    private func configureSocket(target: Target, errorOut: inout String) -> Bool {
        if let streamID = target.streamID, !setOption(SRTO_STREAMID, utf8: streamID) {
            errorOut = "set streamid: \(Self.lastErrorString())"
            return false
        }
        if let passphrase = target.passphrase, !setOption(SRTO_PASSPHRASE, utf8: passphrase) {
            errorOut = "set passphrase: \(Self.lastErrorString())"
            return false
        }
        if !setOption(SRTO_LATENCY, int32: target.latencyMs) {
            errorOut = "set latency: \(Self.lastErrorString())"
            return false
        }
        if !setOption(SRTO_PEERIDLETIMEO, int32: 5000) {
            errorOut = "set peer idle timeout: \(Self.lastErrorString())"
            return false
        }
        return true
    }

    /// Resolves host:port to candidate socket addresses, IPv4 before IPv6.
    /// A v4-loopback host also gets an explicit ::1 candidate appended: some
    /// dual-stack UDP listeners (e.g. Go servers on macOS) never receive
    /// v4-mapped loopback datagrams, but accept the same traffic over ::1.
    private static func resolveAll(host: String, port: Int) -> [Data] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var list: UnsafeMutablePointer<addrinfo>?
        var results: [Data] = []
        if getaddrinfo(host, String(port), &hints, &list) == 0, let first = list {
            defer { freeaddrinfo(first) }
            var node: UnsafeMutablePointer<addrinfo>? = first
            while let current = node {
                if let addr = current.pointee.ai_addr, current.pointee.ai_addrlen > 0 {
                    results.append(Data(bytes: addr, count: Int(current.pointee.ai_addrlen)))
                }
                node = current.pointee.ai_next
            }
        }
        // sa_family lives at byte offset 1 on Darwin; AF_INET(2) < AF_INET6(30).
        results.sort { a, b in
            a.withUnsafeBytes { $0.load(fromByteOffset: 1, as: UInt8.self) }
                < b.withUnsafeBytes { $0.load(fromByteOffset: 1, as: UInt8.self) }
        }
        if host == "localhost" || host.hasPrefix("127.") {
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr6.sin6_addr = in6addr_loopback
            let candidate = withUnsafeBytes(of: &addr6) { Data($0) }
            if !results.contains(candidate) { results.append(candidate) }
        }
        return results
    }

    // MARK: - Media send

    func sendVideo(_ frame: EncodedVideoFrame) {
        queue.async { [weak self] in self?.sendVideoOnQueue(frame) }
    }

    private func sendVideoOnQueue(_ frame: EncodedVideoFrame) {
        guard state == .streaming else { return }

        let queued = refreshQueuedBytes()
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

        enqueueAndFlush(muxer.packVideo(frame))
        guard state == .streaming else { return }  // flush may have failed
        statsLock.lock()
        statsValue.videoFramesSent += 1
        statsLock.unlock()
    }

    func sendAudio(_ frame: EncodedAudioFrame) {
        queue.async { [weak self] in self?.sendAudioOnQueue(frame) }
    }

    private func sendAudioOnQueue(_ frame: EncodedAudioFrame) {
        guard state == .streaming, mediaInfo.audioConfig != nil else { return }
        refreshQueuedBytes()
        enqueueAndFlush(muxer.packAudio(frame))  // audio is never dropped
        guard state == .streaming else { return }
        statsLock.lock()
        statsValue.audioFramesSent += 1
        statsLock.unlock()
    }

    /// Appends muxed TS bytes and sends whole 1316-byte chunks; a short
    /// remainder stays buffered for the next call.
    private func enqueueAndFlush(_ data: Data) {
        guard !data.isEmpty else { return }
        pendingBuffer.append(data)
        guard socket != Self.invalidSocket else { return }

        var offset = 0
        var sendFailed = false
        pendingBuffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            while raw.count - offset >= Self.chunkSize {
                if srt_sendmsg2(socket, base + offset, Int32(Self.chunkSize), nil)
                    == Self.errorResult {
                    sendFailed = true
                    return
                }
                offset += Self.chunkSize
            }
        }

        if offset > 0 {
            pendingBuffer = Data(pendingBuffer.dropFirst(offset))
            statsLock.lock()
            statsValue.bytesSent += UInt64(offset)
            let now = CFAbsoluteTimeGetCurrent()
            bandwidthSamples.append((now, offset))
            if let first = bandwidthSamples.first, now - first.time > 4 {
                bandwidthSamples.removeAll { now - $0.time > 2.5 }
            }
            statsLock.unlock()
        }
        if sendFailed {
            finishFailed("SRT send failed: \(Self.lastErrorString())")
        }
    }

    /// Reads SRTO_SNDDATA (packets awaiting transmission) and caches the byte
    /// estimate into the stats snapshot. Queue-confined.
    @discardableResult
    private func refreshQueuedBytes() -> Int {
        var queued = pendingBuffer.count
        if socket != Self.invalidSocket {
            var pendingPackets: Int32 = 0
            var length = Int32(MemoryLayout<Int32>.size)
            if srt_getsockflag(socket, SRTO_SNDDATA, &pendingPackets, &length)
                != Self.errorResult {
                queued = Int(pendingPackets) * Self.chunkSize
            }
        }
        statsLock.lock()
        statsValue.queuedBytes = queued
        statsLock.unlock()
        return queued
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
}
