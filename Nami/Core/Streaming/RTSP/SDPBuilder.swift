import Foundation

/// Builds the SDP body for the RTSP ANNOUNCE request (RFC 4566 subset that
/// MediaMTX accepts for record/publish sessions).
enum SDPBuilder {

    static func build(mediaInfo: StreamMediaInfo) -> String {
        var lines: [String] = []
        let sessionID = String(UInt64.random(in: 1_000_000_000...9_999_999_999))
        lines.append("v=0")
        lines.append("o=- \(sessionID) 1 IN IP4 127.0.0.1")
        lines.append("s=Nami")
        lines.append("c=IN IP4 0.0.0.0")
        lines.append("t=0 0")

        let params = mediaInfo.videoParams
        lines.append("m=video 0 RTP/AVP 96")
        lines.append("a=control:streamid=0")
        switch params.codec {
        case .h264:
            lines.append("a=rtpmap:96 H264/90000")
            // profile-level-id = profile_idc + constraint flags + level_idc (SPS bytes 1..3).
            let profileLevelID = params.sps.count >= 4
                ? hex(params.sps.subdata(in: 1..<4), uppercase: true)
                : "42C01F"
            let spropSets = "\(params.sps.base64EncodedString()),\(params.pps.base64EncodedString())"
            lines.append("a=fmtp:96 packetization-mode=1;profile-level-id=\(profileLevelID);"
                + "sprop-parameter-sets=\(spropSets)")
        case .hevc:
            lines.append("a=rtpmap:96 H265/90000")
            var parts: [String] = []
            if let vps = params.vps {
                parts.append("sprop-vps=\(vps.base64EncodedString())")
            }
            parts.append("sprop-sps=\(params.sps.base64EncodedString())")
            parts.append("sprop-pps=\(params.pps.base64EncodedString())")
            lines.append("a=fmtp:96 " + parts.joined(separator: ";"))
        }

        if let audio = mediaInfo.audioConfig {
            let sampleRate = Int(audio.sampleRate)
            lines.append("m=audio 0 RTP/AVP 97")
            lines.append("a=control:streamid=1")
            lines.append("a=rtpmap:97 mpeg4-generic/\(sampleRate)/\(audio.channelCount)")
            lines.append("a=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;"
                + "config=\(hex(audio.audioSpecificConfig, uppercase: false));"
                + "sizelength=13;indexlength=3;indexdeltalength=3")
        }

        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func hex(_ data: Data, uppercase: Bool) -> String {
        data.map { String(format: uppercase ? "%02X" : "%02x", $0) }.joined()
    }
}
