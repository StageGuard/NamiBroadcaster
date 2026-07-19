import Foundation

// MARK: - Message model

/// A fully reassembled RTMP message.
struct RTMPMessage {
    var chunkStreamId: UInt32
    var typeId: UInt8
    var messageStreamId: UInt32
    var timestamp: UInt32
    var payload: Data
}

enum RTMPMessageType {
    static let setChunkSize: UInt8 = 1
    static let abort: UInt8 = 2
    static let acknowledgement: UInt8 = 3
    static let userControl: UInt8 = 4
    static let windowAckSize: UInt8 = 5
    static let setPeerBandwidth: UInt8 = 6
    static let audio: UInt8 = 8
    static let video: UInt8 = 9
    static let dataAMF0: UInt8 = 18
    static let commandAMF3: UInt8 = 17
    static let commandAMF0: UInt8 = 20
}

enum RTMPChunkError: Error, CustomStringConvertible {
    case messageTooLarge(Int)
    case invalidChunkSize(Int)

    var description: String {
        switch self {
        case .messageTooLarge(let length): return "incoming message too large (\(length) bytes)"
        case .invalidChunkSize(let size): return "invalid chunk size \(size)"
        }
    }
}

// MARK: - Outgoing chunking

enum RTMPChunkWriter {

    /// Serializes one complete message as a fmt0 chunk followed by fmt3
    /// continuation chunks, splitting the payload every `chunkSize` bytes.
    static func serialize(chunkStreamId: UInt32, typeId: UInt8, messageStreamId: UInt32,
                          timestamp: UInt32, payload: Data, chunkSize: Int) -> Data {
        let size = max(1, chunkSize)
        var out = Data(capacity: payload.count + 32)
        let extended = timestamp >= 0xFFFFFF

        appendBasicHeader(fmt: 0, csid: chunkStreamId, to: &out)
        appendU24(extended ? 0xFFFFFF : timestamp, to: &out)
        appendU24(UInt32(payload.count), to: &out)
        out.append(typeId)
        // Message stream id is the single little-endian field in RTMP.
        out.append(UInt8(messageStreamId & 0xFF))
        out.append(UInt8((messageStreamId >> 8) & 0xFF))
        out.append(UInt8((messageStreamId >> 16) & 0xFF))
        out.append(UInt8((messageStreamId >> 24) & 0xFF))
        if extended { appendU32(timestamp, to: &out) }

        var remaining = payload[payload.startIndex...]
        var isFirstChunk = true
        repeat {
            if !isFirstChunk {
                appendBasicHeader(fmt: 3, csid: chunkStreamId, to: &out)
                // The extended timestamp is repeated on every continuation chunk.
                if extended { appendU32(timestamp, to: &out) }
            }
            let take = Swift.min(size, remaining.count)
            if take > 0 {
                out.append(remaining.prefix(take))
                remaining = remaining.dropFirst(take)
            }
            isFirstChunk = false
        } while !remaining.isEmpty
        return out
    }

    private static func appendBasicHeader(fmt: UInt8, csid: UInt32, to out: inout Data) {
        if csid < 64 {
            out.append((fmt << 6) | UInt8(csid))
        } else if csid <= 319 {
            out.append(fmt << 6)
            out.append(UInt8(csid - 64))
        } else {
            out.append((fmt << 6) | 1)
            let v = csid - 64
            out.append(UInt8(v & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
        }
    }

    private static func appendU24(_ v: UInt32, to out: inout Data) {
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    private static func appendU32(_ v: UInt32, to out: inout Data) {
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }
}

// MARK: - Incoming chunk stream parser

/// Incremental parser for the server→client RTMP chunk stream. Feed raw
/// socket bytes via `append`; complete messages come back in order.
/// Protocol-control messages that alter parsing (Set Chunk Size, Abort) are
/// applied internally *as they are parsed* so bytes following them in the
/// same read are interpreted with the updated state; they are still emitted.
final class RTMPChunkAssembler {

    private(set) var inChunkSize: Int = 128

    private var buffer: [UInt8] = []
    private var head = 0
    private var streams: [UInt32: ChunkState] = [:]
    private let maxMessageLength = 32 * 1024 * 1024

    private struct ChunkState {
        var timestamp: UInt32 = 0
        /// Raw (possibly extended) timestamp/delta field of the last fmt0/1/2
        /// header; fmt3 message starts add it again (RTMP spec 5.3.1.2.4).
        var lastFieldValue: UInt32 = 0
        var hasExtendedTimestamp = false
        var messageLength = 0
        var messageTypeId: UInt8 = 0
        var messageStreamId: UInt32 = 0
        var payload: [UInt8] = []
        var bytesRemaining = 0
    }

    private enum ParseResult {
        case needMoreData
        case parsed(RTMPMessage?)
    }

    func append(_ data: Data) throws -> [RTMPMessage] {
        buffer.append(contentsOf: data)
        var messages: [RTMPMessage] = []
        while true {
            switch try parseOneChunk() {
            case .needMoreData:
                compact()
                return messages
            case .parsed(let message):
                if let message {
                    applyProtocolControl(message)
                    messages.append(message)
                }
            }
        }
    }

    func abortChunkStream(_ csid: UInt32) {
        streams[csid]?.payload.removeAll(keepingCapacity: true)
        streams[csid]?.bytesRemaining = 0
    }

    // MARK: Parsing

    private func parseOneChunk() throws -> ParseResult {
        var pos = head
        guard buffer.count - pos >= 1 else { return .needMoreData }
        let b0 = buffer[pos]
        pos += 1
        let fmt = b0 >> 6
        var csid = UInt32(b0 & 0x3F)
        if csid == 0 {
            guard buffer.count - pos >= 1 else { return .needMoreData }
            csid = UInt32(buffer[pos]) + 64
            pos += 1
        } else if csid == 1 {
            guard buffer.count - pos >= 2 else { return .needMoreData }
            csid = (UInt32(buffer[pos]) | (UInt32(buffer[pos + 1]) << 8)) + 64
            pos += 2
        }

        var state = streams[csid] ?? ChunkState()
        let continuesMessage = state.bytesRemaining > 0

        switch fmt {
        case 0:
            guard buffer.count - pos >= 11 else { return .needMoreData }
            let tsField = readU24(pos)
            let length = Int(readU24(pos + 3))
            let typeId = buffer[pos + 6]
            let streamId = UInt32(buffer[pos + 7]) | (UInt32(buffer[pos + 8]) << 8)
                | (UInt32(buffer[pos + 9]) << 16) | (UInt32(buffer[pos + 10]) << 24)
            pos += 11
            guard length <= maxMessageLength else { throw RTMPChunkError.messageTooLarge(length) }
            var timestamp = tsField
            state.hasExtendedTimestamp = tsField == 0xFFFFFF
            if state.hasExtendedTimestamp {
                guard buffer.count - pos >= 4 else { return .needMoreData }
                timestamp = readU32(pos)
                pos += 4
            }
            state.timestamp = timestamp
            state.lastFieldValue = timestamp
            state.messageLength = length
            state.messageTypeId = typeId
            state.messageStreamId = streamId
            state.bytesRemaining = length
            state.payload.removeAll(keepingCapacity: true)

        case 1:
            guard buffer.count - pos >= 7 else { return .needMoreData }
            let deltaField = readU24(pos)
            let length = Int(readU24(pos + 3))
            let typeId = buffer[pos + 6]
            pos += 7
            guard length <= maxMessageLength else { throw RTMPChunkError.messageTooLarge(length) }
            var delta = deltaField
            state.hasExtendedTimestamp = deltaField == 0xFFFFFF
            if state.hasExtendedTimestamp {
                guard buffer.count - pos >= 4 else { return .needMoreData }
                delta = readU32(pos)
                pos += 4
            }
            state.timestamp = state.timestamp &+ delta
            state.lastFieldValue = delta
            state.messageLength = length
            state.messageTypeId = typeId
            state.bytesRemaining = length
            state.payload.removeAll(keepingCapacity: true)

        case 2:
            guard buffer.count - pos >= 3 else { return .needMoreData }
            let deltaField = readU24(pos)
            pos += 3
            var delta = deltaField
            state.hasExtendedTimestamp = deltaField == 0xFFFFFF
            if state.hasExtendedTimestamp {
                guard buffer.count - pos >= 4 else { return .needMoreData }
                delta = readU32(pos)
                pos += 4
            }
            state.timestamp = state.timestamp &+ delta
            state.lastFieldValue = delta
            state.bytesRemaining = state.messageLength
            state.payload.removeAll(keepingCapacity: true)

        default: // fmt 3: header fully inherited
            if state.hasExtendedTimestamp {
                guard buffer.count - pos >= 4 else { return .needMoreData }
                // Servers differ on repeating the extended timestamp for fmt3
                // chunks; consume it only when it matches the announced value.
                if readU32(pos) == state.lastFieldValue { pos += 4 }
            }
            if !continuesMessage {
                state.timestamp = state.timestamp &+ state.lastFieldValue
                state.bytesRemaining = state.messageLength
                state.payload.removeAll(keepingCapacity: true)
            }
        }

        let take = Swift.min(state.bytesRemaining, inChunkSize)
        guard buffer.count - pos >= take else { return .needMoreData }
        if take > 0 {
            state.payload.append(contentsOf: buffer[pos..<(pos + take)])
            pos += take
            state.bytesRemaining -= take
        }
        head = pos

        var completed: RTMPMessage?
        if state.bytesRemaining == 0 {
            completed = RTMPMessage(
                chunkStreamId: csid,
                typeId: state.messageTypeId,
                messageStreamId: state.messageStreamId,
                timestamp: state.timestamp,
                payload: Data(state.payload))
            state.payload.removeAll(keepingCapacity: true)
        }
        streams[csid] = state
        return .parsed(completed)
    }

    /// Applies parser-affecting protocol control messages mid-stream.
    private func applyProtocolControl(_ message: RTMPMessage) {
        switch message.typeId {
        case RTMPMessageType.setChunkSize:
            guard message.payload.count >= 4 else { return }
            let size = Int(readPayloadU32(message.payload) & 0x7FFF_FFFF)
            if size > 0 { inChunkSize = size }
        case RTMPMessageType.abort:
            guard message.payload.count >= 4 else { return }
            abortChunkStream(readPayloadU32(message.payload))
        default:
            break
        }
    }

    private func compact() {
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 4096 {
            buffer.removeFirst(head)
            head = 0
        }
    }

    private func readU24(_ index: Int) -> UInt32 {
        UInt32(buffer[index]) << 16 | UInt32(buffer[index + 1]) << 8 | UInt32(buffer[index + 2])
    }

    private func readU32(_ index: Int) -> UInt32 {
        UInt32(buffer[index]) << 24 | UInt32(buffer[index + 1]) << 16
            | UInt32(buffer[index + 2]) << 8 | UInt32(buffer[index + 3])
    }

    private func readPayloadU32(_ payload: Data) -> UInt32 {
        let b = [UInt8](payload.prefix(4))
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }
}
