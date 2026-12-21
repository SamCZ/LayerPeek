import Foundation

/// One RTP packet, taken apart.
public struct RTPPacket: Sendable {
    public let payloadType: UInt8
    public let marker: Bool
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let payload: Data

    public init?(_ data: Data) {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(16))
        guard bytes[0] >> 6 == 2 else { return nil } // version
        let hasPadding = bytes[0] & 0x20 != 0
        let hasExtension = bytes[0] & 0x10 != 0
        let sources = Int(bytes[0] & 0x0F)
        marker = bytes[1] & 0x80 != 0
        payloadType = bytes[1] & 0x7F
        sequenceNumber = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        timestamp = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])

        var start = 12 + 4 * sources
        if hasExtension {
            guard data.count >= start + 4 else { return nil }
            let base = data.startIndex + start
            let words = Int(data[base + 2]) << 8 | Int(data[base + 3])
            start += 4 + 4 * words
        }
        var end = data.count
        if hasPadding, end > start {
            end -= Int(data[data.startIndex + end - 1])
        }
        guard start <= end else { return nil }
        payload = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
    }
}

/// One picture's worth of H.264: the NAL units of an access unit, without start codes.
public struct H264AccessUnit: Sendable {
    public var nalUnits: [Data] = []
    public var rtpTimestamp: UInt32 = 0
    /// Holds an IDR slice: decodable on its own.
    public var isKeyframe = false
    /// Packets of it were lost; it cannot be decoded.
    public var isDamaged = false
}

/// Turns RTP packets into access units (RFC 6184: single NAL units, STAP-A, FU-A).
///
/// Besides what the RFC describes it takes what the UniFormation GK3 Pro sends. That printer's server
/// (ireader/media-server) fragments the encoder's byte stream as it is, start code included, so a
/// reassembled FU-A "NAL unit" is really `00 00 00 01 <NAL> [00 00 00 01 <NAL> ...]` with a NAL header of 0.
/// It also never sets the marker bit; the end of a picture only shows when the timestamp changes. A unit
/// that starts with a start code is therefore split at its start codes.
public struct H264Depacketizer: Sendable {
    public private(set) var lostPackets = 0

    private var expectedSequence: UInt16?
    private var current = H264AccessUnit()
    private var hasCurrent = false
    private var fragment: Data?

    public init() {}

    /// Takes a packet; returns the access units it completed (usually none or one).
    public mutating func push(_ packet: RTPPacket) -> [H264AccessUnit] {
        var completed: [H264AccessUnit] = []

        var gap = false
        if let expected = expectedSequence, packet.sequenceNumber != expected {
            let distance = packet.sequenceNumber &- expected
            if distance >= 0x8000 {
                return [] // late or doubled: its place has passed
            }
            lostPackets += Int(distance)
            gap = true
        }
        expectedSequence = packet.sequenceNumber &+ 1

        if hasCurrent, packet.timestamp != current.rtpTimestamp {
            // Without a marker bit this is how a picture ends. If packets are missing just here, they may
            // have been its last ones: it cannot be trusted.
            if gap { current.isDamaged = true }
            finish(into: &completed)
        }
        if !hasCurrent {
            current = H264AccessUnit()
            current.rtpTimestamp = packet.timestamp
            hasCurrent = true
        }
        if gap {
            current.isDamaged = true
            fragment = nil
        }

        let payload = packet.payload
        guard let first = payload.first else { return completed }
        let type = first & 0x1F
        switch type {
        case 24: // STAP-A: several NAL units, each behind a 16-bit length
            var index = payload.startIndex + 1
            while index + 2 <= payload.endIndex {
                let length = Int(payload[index]) << 8 | Int(payload[index + 1])
                index += 2
                guard length > 0, index + length <= payload.endIndex else { break }
                add(unit: payload.subdata(in: index..<(index + length)))
                index += length
            }
        case 28: // FU-A: a piece of one NAL unit
            guard payload.count >= 2 else { break }
            let header = payload[payload.startIndex + 1]
            let isStart = header & 0x80 != 0
            let isEnd = header & 0x40 != 0
            let body = payload.suffix(from: payload.startIndex + 2)
            if isStart {
                if fragment != nil { current.isDamaged = true } // the one before never ended
                var unit = Data(capacity: 64 * 1024)
                unit.append((first & 0xE0) | (header & 0x1F))
                unit.append(body)
                fragment = unit
            } else if fragment != nil {
                fragment?.append(body)
            } else {
                current.isDamaged = true // a middle piece without its beginning
            }
            if isEnd, let unit = fragment {
                fragment = nil
                add(unit: unit)
            }
        case 25, 26, 27, 29, 30, 31:
            break // STAP-B, MTAP, FU-B: not sent by cameras like these
        default:
            add(unit: payload) // a single NAL unit (or, type 0, a start-coded piece of byte stream)
        }

        if packet.marker {
            finish(into: &completed)
        }
        return completed
    }

    /// Forgets everything that is half received (after a break in the stream).
    public mutating func reset() {
        expectedSequence = nil
        current = H264AccessUnit()
        hasCurrent = false
        fragment = nil
    }

    private mutating func finish(into completed: inout [H264AccessUnit]) {
        if fragment != nil {
            fragment = nil
            current.isDamaged = true
        }
        if hasCurrent, !current.nalUnits.isEmpty || current.isDamaged {
            completed.append(current)
        }
        current = H264AccessUnit()
        hasCurrent = false
    }

    private mutating func add(unit: Data) {
        if H264Depacketizer.startsWithStartCode(unit) {
            for nal in H264Depacketizer.splitByteStream(unit) {
                add(nal: nal)
            }
        } else {
            add(nal: unit)
        }
    }

    private mutating func add(nal: Data) {
        guard let header = nal.first else { return }
        let type = header & 0x1F
        if type == 0 || type == 9 { return } // nothing, or an access unit delimiter
        if type == 5 { current.isKeyframe = true }
        current.nalUnits.append(nal)
    }

    static func startsWithStartCode(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let s = data.startIndex
        if data[s] != 0 || data[s + 1] != 0 { return false }
        return data[s + 2] == 1 || (data[s + 2] == 0 && data[s + 3] == 1)
    }

    /// The NAL units of an H.264 byte stream (Annex B): what lies between its start codes.
    public static func splitByteStream(_ data: Data) -> [Data] {
        var units: [Data] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var starts: [(code: Int, payload: Int)] = []
            var i = 0
            while i + 3 <= count {
                if bytes[i + 2] > 1 {
                    i += 3 // no start code can end here
                } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                } else {
                    i += 1
                }
            }
            for (index, start) in starts.enumerated() {
                var end = index + 1 < starts.count ? starts[index + 1].code : count
                // Zero bytes in front of the next start code belong to it (the four-byte form).
                while end > start.payload, index + 1 < starts.count, bytes[end - 1] == 0 {
                    end -= 1
                }
                if end > start.payload {
                    units.append(Data(bytes: bytes.baseAddress! + start.payload, count: end - start.payload))
                }
            }
        }
        return units
    }
}
