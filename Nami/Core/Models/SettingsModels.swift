import Foundation
import CoreGraphics

// MARK: - Camera

enum CameraPosition: String, Codable, CaseIterable, Identifiable {
    case back, front
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum CameraLens: String, Codable, CaseIterable, Identifiable {
    case ultraWide, wide, telephoto
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ultraWide: return "0.5x"
        case .wide: return "1x"
        case .telephoto: return "Tele"
        }
    }
}

enum StabilizationSetting: String, Codable, CaseIterable, Identifiable {
    case off, standard, cinematic, cinematicExtended, cinematicExtendedEnhanced, auto
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Std"
        case .cinematic: return "Cine"
        case .cinematicExtended: return "Cine Ext"
        case .cinematicExtendedEnhanced: return "Cine++"
        case .auto: return "Auto"
        }
    }
}

enum WhiteBalanceSetting: String, Codable, CaseIterable, Identifiable {
    case auto, fixed
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum CaptureResolution: String, Codable, CaseIterable, Identifiable {
    case r480p, r540p, r720p, r1080p, r2160p
    var id: String { rawValue }
    /// Landscape dimensions (width x height).
    var size: (width: Int, height: Int) {
        switch self {
        case .r480p: return (854, 480)
        case .r540p: return (960, 540)
        case .r720p: return (1280, 720)
        case .r1080p: return (1920, 1080)
        case .r2160p: return (3840, 2160)
        }
    }
    var label: String {
        switch self {
        case .r480p: return "480p"
        case .r540p: return "540p"
        case .r720p: return "720p (HD)"
        case .r1080p: return "1080p (FHD)"
        case .r2160p: return "2160p (4K)"
        }
    }
}

enum FrameRateSetting: Int, Codable, CaseIterable, Identifiable {
    case fps24 = 24, fps25 = 25, fps30 = 30, fps50 = 50, fps60 = 60
    var id: Int { rawValue }
    var label: String { "\(rawValue)" }
}

enum StreamOrientation: String, Codable, CaseIterable, Identifiable {
    case landscape, portrait
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum MultiCamMode: String, Codable, CaseIterable, Identifiable {
    case off, pictureInPicture, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .pictureInPicture: return "Picture in Picture"
        case .custom: return "Custom Layout"
        }
    }
}

/// Normalized (0...1) rect, Codable-friendly.
struct NormRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }
}

struct MultiCamLayout: Codable, Equatable {
    /// Normalized frame of the primary (full) camera; custom mode only.
    var primaryRect: NormRect = NormRect(x: 0, y: 0, width: 1, height: 1)
    /// Normalized frame of the secondary camera overlay.
    var secondaryRect: NormRect = NormRect(x: 0.65, y: 0.05, width: 0.3, height: 0.3)
}

struct CameraSettings: Codable, Equatable {
    var initialCamera: CameraPosition = .back
    var backLens: CameraLens = .wide
    var frontLens: CameraLens = .wide
    var resolution: CaptureResolution = .r720p
    var frameRate: FrameRateSetting = .fps30
    var orientation: StreamOrientation = .landscape
    var initialZoom: Double = 1.0
    var stabilization: StabilizationSetting = .off
    var multiCamMode: MultiCamMode = .off
    var multiCamLayout: MultiCamLayout = MultiCamLayout()
}

// MARK: - Video encoding

enum VideoCodecSetting: String, Codable, CaseIterable, Identifiable {
    case h264, hevc
    var id: String { rawValue }
    var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }
}

enum BitrateMode: String, Codable, CaseIterable, Identifiable {
    case cbr, vbr
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
}

enum AdaptiveBitrateMode: String, Codable, CaseIterable, Identifiable {
    case off, logarithmicDescend, ladderAscend, hybrid
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .logarithmicDescend: return "Logarithmic Descend"
        case .ladderAscend: return "Ladder Ascend"
        case .hybrid: return "Hybrid"
        }
    }
}

struct VideoEncodingSettings: Codable, Equatable {
    /// When true, bitrate is derived from resolution/framerate/codec; `customBitrateKbps` ignored.
    var matchResolutionBitrate: Bool = true
    var customBitrateKbps: Int = 2500
    var keyframeIntervalSeconds: Double = 2.0
    var bitrateMode: BitrateMode = .cbr
    var codec: VideoCodecSetting = .h264
    var hdrVideo: Bool = false
    var adaptiveBitrate: AdaptiveBitrateMode = .off

    /// Recommended bitrate (bps) for a resolution/fps/codec combination.
    static func recommendedBitrate(resolution: CaptureResolution, fps: Int, codec: VideoCodecSetting) -> Int {
        let base: Int
        switch resolution {
        case .r480p: base = 1_200_000
        case .r540p: base = 1_500_000
        case .r720p: base = 2_500_000
        case .r1080p: base = 4_500_000
        case .r2160p: base = 12_000_000
        }
        let fpsScaled = fps > 30 ? Int(Double(base) * 1.5) : base
        return codec == .hevc ? Int(Double(fpsScaled) * 0.75) : fpsScaled
    }

    func resolvedBitrate(resolution: CaptureResolution, fps: Int) -> Int {
        matchResolutionBitrate
            ? Self.recommendedBitrate(resolution: resolution, fps: fps, codec: codec)
            : customBitrateKbps * 1000
    }
}

// MARK: - Audio

enum AudioInputKind: String, Codable, CaseIterable, Identifiable {
    case auto, builtIn, headset, bluetooth
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .builtIn: return "Built-in Mic"
        case .headset: return "Headset Mic"
        case .bluetooth: return "Bluetooth Mic"
        }
    }
}

enum MicPosition: String, Codable, CaseIterable, Identifiable {
    case auto, bottom, front, back
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum AudioChannelSetting: Int, Codable, CaseIterable, Identifiable {
    case mono = 1, stereo = 2
    var id: Int { rawValue }
    var label: String { self == .mono ? "Mono" : "Stereo" }
}

enum AudioSampleRateSetting: Int, Codable, CaseIterable, Identifiable {
    case hz44100 = 44100, hz48000 = 48000
    var id: Int { rawValue }
    var label: String { self == .hz44100 ? "44.1 kHz" : "48 kHz" }
}

enum AudioBitrateSetting: Int, Codable, CaseIterable, Identifiable {
    case k32 = 32, k64 = 64, k96 = 96, k128 = 128, k160 = 160, k192 = 192, k256 = 256
    var id: Int { rawValue }
    var label: String { "\(rawValue) kbps" }
}

struct AudioSettings: Codable, Equatable {
    var inputKind: AudioInputKind = .auto
    var micPosition: MicPosition = .auto
    var channels: AudioChannelSetting = .mono
    var bitrate: AudioBitrateSetting = .k128
    var sampleRate: AudioSampleRateSetting = .hz48000
    /// Linear gain 0...2 (1 = unity).
    var inputGain: Double = 1.0
}

// MARK: - Display

enum PreviewMode: String, Codable, CaseIterable, Identifiable {
    case fill, fit
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

struct DisplaySettings: Codable, Equatable {
    var previewMode: PreviewMode = .fill
    var showGrid: Bool = false
    var showHorizonLevel: Bool = false
    var showVUMeter: Bool = true
}

// MARK: - Root

struct AppSettings: Codable, Equatable {
    var camera: CameraSettings = CameraSettings()
    var video: VideoEncodingSettings = VideoEncodingSettings()
    var audio: AudioSettings = AudioSettings()
    var display: DisplaySettings = DisplaySettings()

    /// Stream dimensions honoring the configured orientation.
    var streamSize: (width: Int, height: Int) {
        let s = camera.resolution.size
        return camera.orientation == .portrait ? (s.height, s.width) : (s.width, s.height)
    }
}
