import Foundation

/// Packetizes encoded frames into RTP packets: H.264 per RFC 6184 (single NALU
/// + FU-A), H.265 per RFC 7798 (single NALU + FU), AAC per RFC 3640 (AAC-hbr).
/// One instance per track. Not thread-safe — the transport drives it from its
/// own serial queue.
final class RTPPacketizer {

    /// Maximum RTP payload size; keeps packets comfortably under one MTU.
    static let maxPayloadSize = 1400

    let payloadType: UInt8
    let clockRate: Double
    let ssrc: UInt32
    private var sequenceNumber: UInt16
    private(set) var packetCount: UInt32 = 0
    private var octetCount: UInt32 = 0
    private var lastTimestamp: UInt32 = 0
    private var lastTimestampHostTime: CFAbsoluteTime = 0

    init(payloadType: UInt8, clockRate: Double) {
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.ssrc = UInt32.random(in: UInt32.min...UInt32.max)
        self.sequenceNumber = UInt16.random(in: UInt16.min...UInt16.max)
    }

    // MARK: - H.264 (RFC 6184)

    func packetsForH264(_ frame: EncodedVideoFrame, sps: Data, pps: Data) -> [Data] {
        let nalus = Self.splitAVCC(frame.data).filter { nalu in
            guard let first = nalu.first else { return false }
            return (first & 0x1F) != 9  // drop access unit delimiters
        }
        guard !nalus.isEmpty else { return [] }
        let timestamp = rtpTimestamp(frame.ptsSeconds)
        var packets: [Data] = []
        if frame.isKeyframe {
            // In-band parameter sets before every IDR keep late joiners decodable.
            packets.append(makePacket(payload: sps, timestamp: timestamp, marker: false))
            packets.append(makePacket(payload: pps, timestamp: timestamp, marker: false))
        }
        for (index, nalu) in nalus.enumerated() {
            let lastNALU = index == nalus.count - 1
            if nalu.count - 1 <= Self.maxPayloadSize {
                packets.append(makePacket(payload: nalu, timestamp: timestamp, marker: lastNALU))
            } else {
                let header = nalu[nalu.startIndex]
                let indicator = (header & 0x60) | 28  // FU-A, original NRI
                let naluType = header & 0x1F
                appendFragments(of: nalu.dropFirst(1), to: &packets, timestamp: timestamp,
                                markerOnLast: lastNALU) { isStart, isEnd in
                    Data([indicator, (isStart ? 0x80 : 0) | (isEnd ? 0x40 : 0) | naluType])
                }
            }
        }
        return packets
    }

    // MARK: - H.265 (RFC 7798)

    func packetsForH265(_ frame: EncodedVideoFrame, vps: Data?, sps: Data, pps: Data) -> [Data] {
        let nalus = Self.splitAVCC(frame.data).filter { $0.count >= 2 }
        guard !nalus.isEmpty else { return [] }
        let timestamp = rtpTimestamp(frame.ptsSeconds)
        var packets: [Data] = []
        let containsIRAP = nalus.contains { nalu in
            let type = (nalu[nalu.startIndex] >> 1) & 0x3F
            return (16...21).contains(type)
        }
        if containsIRAP {
            if let vps {
                packets.append(makePacket(payload: vps, timestamp: timestamp, marker: false))
            }
            packets.append(makePacket(payload: sps, timestamp: timestamp, marker: false))
            packets.append(makePacket(payload: pps, timestamp: timestamp, marker: false))
        }
        for (index, nalu) in nalus.enumerated() {
            let lastNALU = index == nalus.count - 1
            if nalu.count - 2 <= Self.maxPayloadSize {
                packets.append(makePacket(payload: nalu, timestamp: timestamp, marker: lastNALU))
            } else {
                let byte0 = nalu[nalu.startIndex]
                let byte1 = nalu[nalu.startIndex + 1]
                let naluType = (byte0 >> 1) & 0x3F
                // FU PayloadHdr: type 49, F bit + layer/TID bits carried over.
                let payloadHdr0 = UInt8(49 << 1) | (byte0 & 0x81)
                appendFragments(of: nalu.dropFirst(2), to: &packets, timestamp: timestamp,
                                markerOnLast: lastNALU) { isStart, isEnd in
                    Data([payloadHdr0, byte1, (isStart ? 0x80 : 0) | (isEnd ? 0x40 : 0) | naluType])
                }
            }
        }
        return packets
    }

    // MARK: - AAC (RFC 3640, AAC-hbr)

    func packetsForAAC(_ frame: EncodedAudioFrame) -> [Data] {
        guard !frame.data.isEmpty else { return [] }
        let timestamp = rtpTimestamp(frame.ptsSeconds)
        // 13-bit AU size + 3-bit AU index (0), preceded by AU-headers-length (16 bits).
        let sizeBits = UInt16(min(frame.data.count, 0x1FFF)) << 3
        var payload = Data([0x00, 0x10])
        payload.append(UInt8(sizeBits >> 8))
        payload.append(UInt8(sizeBits & 0xFF))
        payload.append(frame.data)
        return [makePacket(payload: payload, timestamp: timestamp, marker: true)]
    }

    // MARK: - Shared

    private func rtpTimestamp(_ ptsSeconds: Double) -> UInt32 {
        let timestamp = UInt32(truncatingIfNeeded: Int64((ptsSeconds * clockRate).rounded()))
        lastTimestamp = timestamp
        lastTimestampHostTime = CFAbsoluteTimeGetCurrent()
        return timestamp
    }

    private func appendFragments(of body: Data, to packets: inout [Data], timestamp: UInt32,
                                 markerOnLast: Bool, header: (Bool, Bool) -> Data) {
        var offset = body.startIndex
        var isStart = true
        while offset < body.endIndex {
            let end = min(offset + Self.maxPayloadSize, body.endIndex)
            let isEnd = end == body.endIndex
            var payload = header(isStart, isEnd)
            payload.append(body[offset..<end])
            packets.append(makePacket(payload: payload, timestamp: timestamp,
                                      marker: markerOnLast && isEnd))
            isStart = false
            offset = end
        }
    }

    private func makePacket(payload: Data, timestamp: UInt32, marker: Bool) -> Data {
        var packet = Data(capacity: 12 + payload.count)
        packet.append(0x80)  // V=2, no padding/extension/CSRC
        packet.append((marker ? 0x80 : 0x00) | payloadType)
        packet.append(UInt8(sequenceNumber >> 8))
        packet.append(UInt8(sequenceNumber & 0xFF))
        sequenceNumber &+= 1
        appendUInt32(&packet, timestamp)
        appendUInt32(&packet, ssrc)
        packet.append(payload)
        packetCount &+= 1
        octetCount &+= UInt32(payload.count)
        return packet
    }

    /// Builds an RTCP Sender Report (RFC 3550 §6.4.1) anchoring this track's
    /// RTP clock to wall-clock NTP time for receiver-side A/V sync.
    func makeSenderReport() -> Data {
        let ntp = Date().timeIntervalSince1970 + 2_208_988_800  // seconds since 1900-01-01
        // Map "now" onto the RTP clock by extrapolating from the last packetized frame.
        let elapsed = lastTimestampHostTime > 0
            ? CFAbsoluteTimeGetCurrent() - lastTimestampHostTime : 0
        let rtpNow = lastTimestamp &+ UInt32(truncatingIfNeeded: Int64((elapsed * clockRate).rounded()))
        var packet = Data(capacity: 28)
        packet.append(0x80)  // V=2, no padding, RC=0
        packet.append(200)   // PT=SR
        packet.append(0x00)
        packet.append(0x06)  // length: 7 words minus one
        appendUInt32(&packet, ssrc)
        appendUInt32(&packet, UInt32(truncatingIfNeeded: Int64(ntp)))
        appendUInt32(&packet, UInt32(truncatingIfNeeded: Int64(ntp.truncatingRemainder(dividingBy: 1) * 4_294_967_296)))
        appendUInt32(&packet, rtpNow)
        appendUInt32(&packet, packetCount)
        appendUInt32(&packet, octetCount)
        return packet
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    /// Splits an AVCC buffer (4-byte big-endian length prefixes) into raw NALUs.
    static func splitAVCC(_ data: Data) -> [Data] {
        var nalus: [Data] = []
        var index = data.startIndex
        while data.endIndex - index >= 4 {
            let length = Int(data[index]) << 24 | Int(data[index + 1]) << 16
                | Int(data[index + 2]) << 8 | Int(data[index + 3])
            index += 4
            guard length > 0, data.endIndex - index >= length else { break }
            nalus.append(Data(data[index..<(index + length)]))
            index += length
        }
        return nalus
    }
}
