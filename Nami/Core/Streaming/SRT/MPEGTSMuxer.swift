import Foundation

/// From-scratch MPEG-TS (ISO/IEC 13818-1) muxer emitting 188-byte transport
/// stream packets for a single program: H.264/HEVC video (PID 0x0100, which
/// also carries the PCR) plus optional AAC audio wrapped in ADTS (PID 0x0101).
///
/// NOT thread-safe by design: the owning transport confines every call to its
/// private serial queue, so the muxer performs no internal locking.
final class MPEGTSMuxer {

    // MARK: - Layout constants

    private static let packetSize = 188
    private static let patPID: UInt16 = 0x0000
    private static let pmtPID: UInt16 = 0x1000
    private static let videoPID: UInt16 = 0x0100  // also the PCR PID
    private static let audioPID: UInt16 = 0x0101
    /// PSI repetition interval: 0.4 s in 90 kHz ticks.
    private static let psiInterval: UInt64 = 36_000
    /// Maximum spacing between PCRs: 0.08 s in 90 kHz ticks.
    private static let pcrInterval: UInt64 = 7_200
    /// PCR leads the media DTS by 100 ms (90 kHz ticks).
    private static let pcrLead: UInt64 = 9_000

    // MARK: - Immutable configuration

    private let videoParams: VideoParameterSets
    private let audioConfig: AudioStreamConfig?
    private let patSection: Data
    private let pmtSection: Data
    private let adtsSamplingIndex: UInt8
    private let adtsChannelConfig: UInt8

    // MARK: - Mux state

    /// 4-bit continuity counter per PID, incremented only on packets that
    /// carry payload (every packet this muxer emits does).
    private var continuityCounters: [UInt16: UInt8] = [:]
    /// Mux time (90 kHz) at which PAT+PMT were last emitted; nil = never.
    private var lastPSITime: UInt64?
    /// DTS (90 kHz) of the last video PES whose first packet carried a PCR.
    private var lastPCRTime: UInt64?

    // MARK: - Init

    init(videoParams: VideoParameterSets, audioConfig: AudioStreamConfig?) {
        self.videoParams = videoParams
        self.audioConfig = audioConfig
        self.patSection = Self.buildPAT()
        self.pmtSection = Self.buildPMT(codec: videoParams.codec, hasAudio: audioConfig != nil)
        if let audioConfig {
            self.adtsSamplingIndex = Self.samplingFrequencyIndex(for: audioConfig.sampleRate)
            self.adtsChannelConfig = UInt8(clamping: audioConfig.channelCount)
        } else {
            self.adtsSamplingIndex = 4  // 44.1 kHz placeholder, never emitted
            self.adtsChannelConfig = 2
        }
    }

    // MARK: - Public API

    /// Muxes one encoded video access unit (AVCC layout) into TS packets.
    /// The returned Data is always a whole number of 188-byte packets and
    /// includes PAT+PMT when due (before every keyframe and at least every
    /// 0.4 s of mux time).
    func packVideo(_ frame: EncodedVideoFrame) -> Data {
        let pts = Self.clock90k(frame.ptsSeconds)
        let dts = Self.clock90k(frame.dtsSeconds)

        var out = Data(capacity: frame.data.count + frame.data.count / 184 * 4 + 1024)
        appendPSIIfDue(at: dts, beforeKeyframe: frame.isKeyframe, into: &out)

        // PCR rides the video PID's adaptation field: on every keyframe start
        // and whenever the DTS advanced >= 0.08 s past the last PCR.
        var pcr: UInt64?
        // Elapsed-tick math is modulo 2^33 so the 90 kHz wrap (~26.5 h in)
        // doesn't starve PCR emission until the next keyframe.
        let pcrElapsed = lastPCRTime.map { (dts &- $0) & 0x1_FFFF_FFFF }
        if frame.isKeyframe || pcrElapsed == nil || pcrElapsed! >= Self.pcrInterval {
            pcr = (dts &- Self.pcrLead) & 0x1_FFFF_FFFF
            lastPCRTime = dts
        }

        let pes = videoPES(pts: pts, dts: dts, payload: annexBAccessUnit(frame))
        appendTSPackets(pid: Self.videoPID, pes: pes, pcr: pcr,
                        randomAccess: frame.isKeyframe, into: &out)
        return out
    }

    /// Muxes one raw AAC access unit (ADTS header prepended) into TS packets.
    /// Returns empty Data when the muxer was configured without audio.
    func packAudio(_ frame: EncodedAudioFrame) -> Data {
        guard audioConfig != nil else { return Data() }
        let pts = Self.clock90k(frame.ptsSeconds)

        var out = Data(capacity: frame.data.count + 256)
        appendPSIIfDue(at: pts, beforeKeyframe: false, into: &out)

        let pes = audioPES(pts: pts, accessUnit: frame.data)
        appendTSPackets(pid: Self.audioPID, pes: pes, pcr: nil,
                        randomAccess: false, into: &out)
        return out
    }

    // MARK: - Timestamps

    /// 90 kHz clock with a +1 s offset so streams never start at/below zero.
    private static func clock90k(_ seconds: Double) -> UInt64 {
        let ticks = (seconds + 1.0) * 90_000
        guard ticks > 0 else { return 0 }
        return UInt64(ticks.rounded()) & 0x1_FFFF_FFFF
    }

    /// 33-bit PTS/DTS field with marker bits. Prefix: '0011' PTS (of a pair),
    /// '0001' DTS, '0010' PTS-only.
    private static func appendTimestamp(prefix: UInt8, _ value: UInt64, to data: inout Data) {
        let v = value & 0x1_FFFF_FFFF
        data.append((prefix << 4) | UInt8((v >> 29) & 0x0E) | 0x01)
        data.append(UInt8((v >> 22) & 0xFF))
        data.append(UInt8((v >> 14) & 0xFE) | 0x01)
        data.append(UInt8((v >> 7) & 0xFF))
        data.append(UInt8((v << 1) & 0xFE) | 0x01)
    }

    /// 6-byte program_clock_reference: 33-bit base, 6 reserved bits, 9-bit
    /// extension (always 0 here).
    private static func pcrField(_ base: UInt64) -> Data {
        let b = base & 0x1_FFFF_FFFF
        return Data([
            UInt8((b >> 25) & 0xFF),
            UInt8((b >> 17) & 0xFF),
            UInt8((b >> 9) & 0xFF),
            UInt8((b >> 1) & 0xFF),
            UInt8(((b & 1) << 7) | 0x7E),  // base LSB + reserved '111111' + ext bit 8
            0x00,                          // extension bits 7...0
        ])
    }

    // MARK: - PES assembly

    /// Video PES: stream_id 0xE0, unbounded length, PTS+DTS.
    private func videoPES(pts: UInt64, dts: UInt64, payload: Data) -> Data {
        var pes = Data(capacity: payload.count + 19)
        pes.append(contentsOf: [0x00, 0x00, 0x01, 0xE0])
        pes.append(contentsOf: [0x00, 0x00])  // PES_packet_length 0 = unbounded
        pes.append(0x84)                      // '10' marker, data_alignment_indicator
        pes.append(0xC0)                      // PTS_DTS_flags '11'
        pes.append(0x0A)                      // PES_header_data_length
        Self.appendTimestamp(prefix: 0b0011, pts, to: &pes)
        Self.appendTimestamp(prefix: 0b0001, dts, to: &pes)
        pes.append(payload)
        return pes
    }

    /// Audio PES: stream_id 0xC0, exact length, PTS only, ADTS-framed payload.
    private func audioPES(pts: UInt64, accessUnit: Data) -> Data {
        let adts = adtsHeader(auSize: accessUnit.count)
        let payloadCount = adts.count + accessUnit.count
        let pesLength = 3 + 5 + payloadCount  // flags(2) + header_length(1) + PTS(5) + payload
        var pes = Data(capacity: payloadCount + 14)
        pes.append(contentsOf: [0x00, 0x00, 0x01, 0xC0])
        pes.append(UInt8((pesLength >> 8) & 0xFF))
        pes.append(UInt8(pesLength & 0xFF))
        pes.append(0x84)  // '10' marker, data_alignment_indicator
        pes.append(0x80)  // PTS_DTS_flags '10' (PTS only)
        pes.append(0x05)  // PES_header_data_length
        Self.appendTimestamp(prefix: 0b0010, pts, to: &pes)
        pes.append(adts)
        pes.append(accessUnit)
        return pes
    }

    /// AVCC access unit -> Annex-B: AUD first, parameter sets before keyframe
    /// AUs, then every NALU converted from 4-byte BE length to start codes.
    private func annexBAccessUnit(_ frame: EncodedVideoFrame) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data(capacity: frame.data.count + 128)

        switch videoParams.codec {
        case .h264:
            out.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x09, 0xF0])       // AUD
        case .hevc:
            out.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50]) // AUD (type 35)
        }

        if frame.isKeyframe {
            var parameterSets: [Data] = []
            if videoParams.codec == .hevc, let vps = videoParams.vps {
                parameterSets.append(vps)
            }
            parameterSets.append(videoParams.sps)
            parameterSets.append(videoParams.pps)
            for set in parameterSets where !set.isEmpty {
                out.append(contentsOf: startCode)
                out.append(set)
            }
        }

        let data = frame.data
        var index = data.startIndex
        while data.distance(from: index, to: data.endIndex) >= 4 {
            let length = Int(data[index]) << 24
                | Int(data[index + 1]) << 16
                | Int(data[index + 2]) << 8
                | Int(data[index + 3])
            let payloadStart = index + 4
            // A zero-length entry is recoverable; only a length overrunning
            // the buffer is malformed.
            if length == 0 {
                index = payloadStart
                continue
            }
            guard data.distance(from: payloadStart, to: data.endIndex) >= length else { break }
            out.append(contentsOf: startCode)
            out.append(data[payloadStart..<(payloadStart + length)])
            index = payloadStart + length
        }
        return out
    }

    /// 7-byte ADTS header: MPEG-4, no CRC, AAC-LC.
    private func adtsHeader(auSize: Int) -> Data {
        let frameLength = auSize + 7
        var header = Data(capacity: 7)
        header.append(0xFF)
        header.append(0xF1)  // syncword tail, MPEG-4, layer '00', protection_absent
        header.append(0x40 | (adtsSamplingIndex << 2) | ((adtsChannelConfig >> 2) & 0x01))
        header.append(((adtsChannelConfig & 0x03) << 6) | UInt8((frameLength >> 11) & 0x03))
        header.append(UInt8((frameLength >> 3) & 0xFF))
        header.append(UInt8((frameLength & 0x07) << 5) | 0x1F)  // buffer fullness 0x7FF (VBR)
        header.append(0xFC)
        return header
    }

    private static func samplingFrequencyIndex(for sampleRate: Double) -> UInt8 {
        switch Int(sampleRate.rounded()) {
        case 96_000: return 0
        case 88_200: return 1
        case 64_000: return 2
        case 48_000: return 3
        case 44_100: return 4
        case 32_000: return 5
        case 24_000: return 6
        case 22_050: return 7
        case 16_000: return 8
        case 12_000: return 9
        case 11_025: return 10
        case 8_000: return 11
        default: return 4
        }
    }

    // MARK: - TS packetization

    /// Splits one complete PES packet into 188-byte TS packets on `pid`.
    /// `pcr` and `randomAccess` apply to the first packet only; a short final
    /// payload is absorbed by an adaptation field padded with 0xFF stuffing.
    private func appendTSPackets(pid: UInt16, pes: Data, pcr: UInt64?,
                                 randomAccess: Bool, into out: inout Data) {
        var offset = pes.startIndex
        var first = true
        while offset < pes.endIndex {
            let remaining = pes.distance(from: offset, to: pes.endIndex)

            // Adaptation field body (flags byte [+ PCR]), first packet only.
            var adaptation: Data?
            if first, randomAccess || pcr != nil {
                var flags: UInt8 = 0
                if randomAccess { flags |= 0x40 }  // random_access_indicator
                if pcr != nil { flags |= 0x10 }    // PCR_flag
                var body = Data([flags])
                if let pcr { body.append(Self.pcrField(pcr)) }
                adaptation = body
            }

            // Stuffing: grow (or create) the adaptation field so that
            // header + adaptation + payload is exactly 188 bytes.
            var capacity = 184 - (adaptation.map { $0.count + 1 } ?? 0)
            if remaining < capacity {
                var body = adaptation ?? Data()
                if body.isEmpty, remaining < 183 {
                    body.append(0x00)  // flags byte, nothing set
                }
                while 184 - (body.count + 1) > remaining {
                    body.append(0xFF)
                }
                adaptation = body  // empty body = 1-byte field (length 0) for remaining == 183
                capacity = remaining
            }

            out.append(0x47)
            out.append((first ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F))
            out.append(UInt8(pid & 0xFF))
            out.append((adaptation != nil ? 0x30 : 0x10) | nextContinuity(pid))
            if let adaptation {
                out.append(UInt8(adaptation.count))
                out.append(adaptation)
            }
            let next = offset + min(capacity, remaining)
            out.append(pes[offset..<next])
            offset = next
            first = false
        }
    }

    private func nextContinuity(_ pid: UInt16) -> UInt8 {
        let value = continuityCounters[pid] ?? 0
        continuityCounters[pid] = (value &+ 1) & 0x0F
        return value
    }

    // MARK: - PSI

    private func appendPSIIfDue(at time: UInt64, beforeKeyframe: Bool, into out: inout Data) {
        // Wrap-safe interval check (see the PCR emission note).
        if !beforeKeyframe, let last = lastPSITime,
           ((time &- last) & 0x1_FFFF_FFFF) < Self.psiInterval { return }
        appendPSIPacket(pid: Self.patPID, section: patSection, into: &out)
        appendPSIPacket(pid: Self.pmtPID, section: pmtSection, into: &out)
        lastPSITime = time
    }

    /// One PSI section always fits a single packet here (PAT 16 B, PMT <= 31 B);
    /// the remainder of the packet is 0xFF-filled per the PSI convention.
    private func appendPSIPacket(pid: UInt16, section: Data, into out: inout Data) {
        var packet = Data(capacity: Self.packetSize)
        packet.append(0x47)
        packet.append(0x40 | UInt8((pid >> 8) & 0x1F))  // payload_unit_start_indicator
        packet.append(UInt8(pid & 0xFF))
        packet.append(0x10 | nextContinuity(pid))
        packet.append(0x00)  // pointer_field
        packet.append(section)
        if packet.count < Self.packetSize {
            packet.append(Data(repeating: 0xFF, count: Self.packetSize - packet.count))
        }
        out.append(packet)
    }

    /// PAT: program 1 -> PMT PID 0x1000.
    private static func buildPAT() -> Data {
        var section = Data([
            0x00,        // table_id: program_association_section
            0xB0, 0x0D,  // section_syntax_indicator=1, '0', '11', section_length=13
            0x00, 0x01,  // transport_stream_id
            0xC1,        // '11', version 0, current_next_indicator=1
            0x00,        // section_number
            0x00,        // last_section_number
            0x00, 0x01,  // program_number 1
            0xF0, 0x00,  // '111' + program_map_PID 0x1000
        ])
        appendCRC32(to: &section)
        return section
    }

    /// PMT: PCR on the video PID; H.264 0x1B / HEVC 0x24; AAC-ADTS 0x0F.
    private static func buildPMT(codec: VideoCodecSetting, hasAudio: Bool) -> Data {
        let sectionLength = 9 + 5 + (hasAudio ? 5 : 0) + 4
        var section = Data([
            0x02,        // table_id: TS_program_map_section
            UInt8(0xB0 | ((sectionLength >> 8) & 0x0F)),
            UInt8(sectionLength & 0xFF),
            0x00, 0x01,  // program_number 1
            0xC1,        // '11', version 0, current_next_indicator=1
            0x00,        // section_number
            0x00,        // last_section_number
            0xE1, 0x00,  // '111' + PCR_PID 0x0100
            0xF0, 0x00,  // '1111' + program_info_length 0
        ])
        section.append(codec == .hevc ? 0x24 : 0x1B)
        section.append(contentsOf: [0xE1, 0x00, 0xF0, 0x00])  // video PID 0x0100, ES_info 0
        if hasAudio {
            section.append(0x0F)
            section.append(contentsOf: [0xE1, 0x01, 0xF0, 0x00])  // audio PID 0x0101, ES_info 0
        }
        appendCRC32(to: &section)
        return section
    }

    private static func appendCRC32(to section: inout Data) {
        let crc = crc32MPEG(section)
        section.append(UInt8((crc >> 24) & 0xFF))
        section.append(UInt8((crc >> 16) & 0xFF))
        section.append(UInt8((crc >> 8) & 0xFF))
        section.append(UInt8(crc & 0xFF))
    }

    // MARK: - MPEG CRC32 (poly 0x04C11DB7, init 0xFFFFFFFF, non-reflected)

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
            }
            table[i] = crc
        }
        return table
    }()

    private static func crc32MPEG(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let index = Int((crc >> 24) ^ UInt32(byte)) & 0xFF
            crc = (crc << 8) ^ crcTable[index]
        }
        return crc
    }
}
