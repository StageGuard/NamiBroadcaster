import Foundation
import CoreMedia

// MARK: - Video encoder

struct VideoEncoderConfig: Equatable {
    var width: Int
    var height: Int
    var fps: Double
    /// Target average bitrate, bps.
    var bitrate: Int
    /// Seconds between keyframes.
    var keyframeInterval: Double
    var codec: VideoCodecSetting
    var bitrateMode: BitrateMode
    var hdr: Bool
}

/// Implemented by VideoToolboxEncoder. Thread-safe; callbacks fire on an
/// internal queue. Emits frames with RAW capture-clock pts/dts seconds
/// (the controller rebases to the stream epoch). B-frame reordering is
/// disabled, so dts == pts always.
protocol VideoEncoding: AnyObject {
    /// Fired once, when the first keyframe is produced (before onEncodedVideo
    /// for that frame). Fired again only if parameter sets change.
    var onParameterSets: ((VideoParameterSets) -> Void)? { get set }
    var onEncodedVideo: ((EncodedVideoFrame) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }

    func start()
    /// Raw pixel-buffer-backed sample from capture; scaled by the session if
    /// dimensions differ from the config.
    func encode(_ sampleBuffer: CMSampleBuffer)
    /// Live bitrate update (ABR / manual). bps.
    func setBitrate(_ bps: Int)
    func requestKeyframe()
    func stop()
}

// MARK: - Audio encoder

struct AudioEncoderConfig: Equatable {
    var sampleRate: Double
    var channels: Int
    /// bps
    var bitrate: Int
}

/// Implemented by AACEncoder. Accepts PCM CMSampleBuffers in whatever format
/// the mic delivers (handles sample-rate/channel conversion internally).
/// Emits raw AAC access units with RAW capture-clock pts seconds.
protocol AudioEncoding: AnyObject {
    /// Fired once before the first onEncodedAudio.
    var onAudioConfig: ((AudioStreamConfig) -> Void)? { get set }
    var onEncodedAudio: ((EncodedAudioFrame) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }

    func encode(_ sampleBuffer: CMSampleBuffer)
    func stop()
}
