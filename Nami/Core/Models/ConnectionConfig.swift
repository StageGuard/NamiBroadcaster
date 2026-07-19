import Foundation

enum StreamProtocolKind: String, Codable, CaseIterable, Identifiable {
    case rtmp, rtmps, rtsp, rtsps, srt, whip, whips
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }

    init?(scheme: String) {
        self.init(rawValue: scheme.lowercased())
    }

    var defaultPort: Int {
        switch self {
        case .rtmp: return 1935
        case .rtmps: return 443
        case .rtsp: return 554
        case .rtsps: return 322
        case .srt: return 8890      // MediaMTX default SRT listener
        case .whip: return 80       // whip:// maps to http://
        case .whips: return 443     // whips:// maps to https://
        }
    }

    var usesTLS: Bool { self == .rtmps || self == .rtsps || self == .whips }
}

struct ConnectionConfig: Codable, Equatable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String = "New Connection"
    /// Full publish URL, e.g. rtmp://host/app/streamKey or rtsp://host:8554/path
    var urlString: String = ""
    var enabled: Bool = true
    var username: String = ""
    var password: String = ""

    var url: URL? { URL(string: urlString) }

    var protocolKind: StreamProtocolKind? {
        guard let scheme = url?.scheme else { return nil }
        return StreamProtocolKind(scheme: scheme)
    }

    var isValid: Bool {
        guard let url, protocolKind != nil else { return false }
        return url.host != nil
    }
}
