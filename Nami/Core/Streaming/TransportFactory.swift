import Foundation

enum TransportFactory {
    /// Returns nil for URLs whose scheme we can't publish to.
    static func make(config: ConnectionConfig, mediaInfo: StreamMediaInfo) -> StreamTransport? {
        switch config.protocolKind {
        case .rtmp, .rtmps:
            return RTMPTransport(config: config, mediaInfo: mediaInfo)
        case .rtsp, .rtsps:
            return RTSPTransport(config: config, mediaInfo: mediaInfo)
        case .srt:
            return SRTTransport(config: config, mediaInfo: mediaInfo)
        case .whip, .whips:
            return WHIPTransport(config: config, mediaInfo: mediaInfo)
        case nil:
            return nil
        }
    }
}
