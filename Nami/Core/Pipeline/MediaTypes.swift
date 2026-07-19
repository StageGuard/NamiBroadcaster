import Foundation
import CoreMedia

// MARK: - Encoded media

struct VideoParameterSets: Equatable {
    var codec: VideoCodecSetting
    /// Raw NAL unit payloads WITHOUT start codes / length prefixes.
    var sps: Data
    var pps: Data
    var vps: Data?   // HEVC only
    /// Raw contents of the avcC (H.264) or hvcC (HEVC) box, extracted from the
    /// encoder's CMFormatDescription extensions. Used directly by RTMP.
    var decoderConfigBox: Data?
}

struct EncodedVideoFrame {
    /// AVCC layout: 4-byte big-endian length prefixed NAL units (no start codes).
    var data: Data
    /// Seconds since the stream epoch (rebased to 0 at stream start).
    var ptsSeconds: Double
    var dtsSeconds: Double
    var isKeyframe: Bool
}

struct EncodedAudioFrame {
    /// One raw AAC access unit (no ADTS header).
    var data: Data
    var ptsSeconds: Double
}

struct AudioStreamConfig: Equatable {
    var sampleRate: Double
    var channelCount: Int
    /// MPEG-4 AudioSpecificConfig bytes (typically 2 bytes for AAC-LC).
    var audioSpecificConfig: Data
}

/// Everything a transport needs to declare/describe the stream before sending frames.
struct StreamMediaInfo {
    var videoParams: VideoParameterSets
    var width: Int
    var height: Int
    var frameRate: Double
    var videoBitrate: Int          // bps
    /// nil when audio is disabled — transport must omit the audio track.
    var audioConfig: AudioStreamConfig?
    var audioBitrate: Int          // bps
}

// MARK: - Transport

enum TransportState: Equatable {
    case idle
    case connecting
    case connected      // handshake done, not yet announced/publishing
    case streaming      // media flowing
    case failed(String)
    case disconnected
}

struct TransportStats {
    var bytesSent: UInt64 = 0
    var videoFramesSent: UInt64 = 0
    var audioFramesSent: UInt64 = 0
    /// Bytes accepted via send*() but not yet written to the socket (backlog).
    var queuedBytes: Int = 0
    var droppedVideoFrames: UInt64 = 0
    /// Measured outgoing rate over the last ~2s window, bits per second.
    var currentBandwidthBps: Double = 0
    var connectedAt: Date?
}

/// A single outgoing stream connection (RTMP, RTSP, SRT, WHIP, ...).
///
/// Implementations own a private serial queue; all methods are safe to call
/// from any thread and must never block the caller. Frames sent while not in
/// `.streaming` state are silently dropped.
protocol StreamTransport: AnyObject {
    var configID: UUID { get }
    var name: String { get }
    var state: TransportState { get }
    /// Fired on an arbitrary internal queue.
    var onStateChange: ((TransportState) -> Void)? { get set }

    func start()
    func stop()
    func sendVideo(_ frame: EncodedVideoFrame)
    func sendAudio(_ frame: EncodedAudioFrame)
    func snapshotStats() -> TransportStats

    // Raw-media transports (WebRTC owns its encoder and, on iOS, its own mic
    // capture). Encoded-frame transports keep the defaults below.

    /// When true the controller also delivers raw capture frames via
    /// sendRawVideo; encoded frames may be ignored by the transport.
    var wantsRawMedia: Bool { get }
    /// Raw (unencoded) video sample buffer, capture-queue cadence.
    func sendRawVideo(_ sampleBuffer: CMSampleBuffer)
    /// Mirrors the app's audio mute toggle for transports whose audio path
    /// bypasses the shared pipeline (e.g. WebRTC's internal mic capture).
    func setAudioEnabled(_ enabled: Bool)
}

extension StreamTransport {
    var wantsRawMedia: Bool { false }
    func sendRawVideo(_ sampleBuffer: CMSampleBuffer) {}
    func setAudioEnabled(_ enabled: Bool) {}
}

// MARK: - UI-facing status

struct ConnectionStatus: Identifiable {
    var id: UUID
    var name: String
    var urlString: String
    var state: TransportState
    var stats: TransportStats
    var reconnectCount: Int = 0

    var stateLabel: String {
        switch state {
        case .idle: return "Idle"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .streaming: return "Streaming"
        case .failed(let msg): return "Failed: \(msg)"
        case .disconnected: return "Disconnected"
        }
    }
}
