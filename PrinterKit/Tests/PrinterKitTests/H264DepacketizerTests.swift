import XCTest
@testable import PrinterKit

final class H264DepacketizerTests: XCTestCase {
    /// An RTP packet: version 2, payload type 96.
    private func packet(_ payload: [UInt8], seq: UInt16, time: UInt32, marker: Bool = false) -> RTPPacket {
        var bytes: [UInt8] = [0x80, (marker ? 0x80 : 0) | 96, UInt8(seq >> 8), UInt8(seq & 0xFF),
                              UInt8(time >> 24), UInt8((time >> 16) & 0xFF), UInt8((time >> 8) & 0xFF), UInt8(time & 0xFF),
                              0x88, 0x92, 0x34, 0x23]
        bytes += payload
        return RTPPacket(Data(bytes))!
    }

    /// FU-A packets carrying `unit` (a whole NAL unit, header first) in pieces of `size` bytes.
    private func fragments(of unit: [UInt8], size: Int, seq: inout UInt16, time: UInt32, markerOnLast: Bool) -> [RTPPacket] {
        let header = unit[0]
        let body = Array(unit.dropFirst())
        var out: [RTPPacket] = []
        var index = 0
        while index < body.count {
            let end = min(index + size, body.count)
            var fu: UInt8 = header & 0x1F
            if index == 0 { fu |= 0x80 }
            if end == body.count { fu |= 0x40 }
            out.append(packet([(header & 0xE0) | 28, fu] + body[index..<end], seq: seq, time: time, marker: markerOnLast && end == body.count))
            seq &+= 1
            index = end
        }
        return out
    }

    func testReadsTheHeader() {
        let p = packet([1, 2, 3], seq: 0xABCD, time: 0x01020304, marker: true)
        XCTAssertEqual(p.payloadType, 96)
        XCTAssertTrue(p.marker)
        XCTAssertEqual(p.sequenceNumber, 0xABCD)
        XCTAssertEqual(p.timestamp, 0x01020304)
        XCTAssertEqual(p.ssrc, 0x88923423)
        XCTAssertEqual([UInt8](p.payload), [1, 2, 3])
        XCTAssertNil(RTPPacket(Data([0x80, 96, 0, 1])), "too short to be RTP")
        XCTAssertNil(RTPPacket(Data([UInt8](repeating: 0, count: 12))), "version 0 is not RTP")
    }

    func testSkipsPaddingAndExtension() {
        // Padding bit, extension bit, one extension word, two bytes of padding.
        let bytes: [UInt8] = [0xB0, 96, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1,
                              0xBE, 0xDE, 0, 1, 9, 9, 9, 9,
                              0x41, 0x55, 0, 2]
        let p = RTPPacket(Data(bytes))!
        XCTAssertEqual([UInt8](p.payload), [0x41, 0x55])
    }

    func testSingleNALUnitsEndAtTheMarker() {
        var d = H264Depacketizer()
        XCTAssertTrue(d.push(packet([0x67, 1, 2], seq: 10, time: 1000)).isEmpty)
        XCTAssertTrue(d.push(packet([0x68, 3], seq: 11, time: 1000)).isEmpty)
        let done = d.push(packet([0x65, 4, 5, 6], seq: 12, time: 1000, marker: true))
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done[0].nalUnits.map { [UInt8]($0) }, [[0x67, 1, 2], [0x68, 3], [0x65, 4, 5, 6]])
        XCTAssertTrue(done[0].isKeyframe)
        XCTAssertFalse(done[0].isDamaged)
        XCTAssertEqual(done[0].rtpTimestamp, 1000)
    }

    func testAggregatedAndFragmentedUnits() {
        var d = H264Depacketizer()
        var seq: UInt16 = 100
        // STAP-A with SPS and PPS, then an IDR slice in three pieces.
        let stap: [UInt8] = [24, 0, 3, 0x67, 1, 2, 0, 2, 0x68, 3]
        XCTAssertTrue(d.push(packet(stap, seq: seq, time: 3000)).isEmpty)
        seq += 1
        let slice: [UInt8] = [0x65] + (0..<250).map { UInt8($0) }
        var done: [H264AccessUnit] = []
        for p in fragments(of: slice, size: 100, seq: &seq, time: 3000, markerOnLast: true) {
            done += d.push(p)
        }
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done[0].nalUnits.count, 3)
        XCTAssertEqual([UInt8](done[0].nalUnits[2]), slice)
        XCTAssertTrue(done[0].isKeyframe)
    }

    /// The UniFormation GK3 Pro: the encoder's byte stream, start codes and all, cut into FU-A pieces whose
    /// NAL type is 0; no marker bit, so a picture ends when the next one's timestamp shows up.
    func testByteStreamInsideFragmentsWithoutMarker() {
        var d = H264Depacketizer()
        var seq: UInt16 = 65530 // runs over 65535 on the way
        let sps: [UInt8] = [0x67, 0x64, 0, 0x1F]
        let pps: [UInt8] = [0x68, 0xEE, 0x3C]
        let idr: [UInt8] = [0x65] + (0..<300).map { UInt8(($0 % 250) + 2) }
        let stream: [UInt8] = [0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps + [0, 0, 0, 1] + idr
        // (As that server builds it: a NAL "header" of 0, then the byte stream.)
        var done: [H264AccessUnit] = []
        for p in fragments(of: [0x00] + stream.dropFirst(), size: 90, seq: &seq, time: 9000, markerOnLast: false) {
            done += d.push(p)
        }
        XCTAssertTrue(done.isEmpty, "nothing says the picture is over yet")

        let p: [UInt8] = [0x41] + (0..<40).map { UInt8($0 + 3) }
        for q in fragments(of: [0x00] + ([0, 0, 0, 1] + p).dropFirst(), size: 90, seq: &seq, time: 9330, markerOnLast: false) {
            done += d.push(q)
        }
        XCTAssertEqual(done.count, 1, "the first picture ends when the second begins")
        XCTAssertEqual(done[0].nalUnits.map { [UInt8]($0) }, [sps, pps, idr])
        XCTAssertTrue(done[0].isKeyframe)
        XCTAssertFalse(done[0].isDamaged)
        XCTAssertEqual(done[0].rtpTimestamp, 9000)
        XCTAssertEqual(d.lostPackets, 0)

        done = d.push(packet([0x41, 1], seq: seq, time: 9660))
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done[0].nalUnits.map { [UInt8]($0) }, [p])
        XCTAssertFalse(done[0].isKeyframe)
    }

    func testALostPieceDamagesOnlyItsPicture() {
        var d = H264Depacketizer()
        var seq: UInt16 = 500
        let first: [UInt8] = [0x41] + [UInt8](repeating: 7, count: 400)
        var pieces = fragments(of: first, size: 100, seq: &seq, time: 100, markerOnLast: true)
        pieces.remove(at: 2) // lost on the way
        var done: [H264AccessUnit] = []
        for p in pieces { done += d.push(p) }
        XCTAssertEqual(done.count, 1)
        XCTAssertTrue(done[0].isDamaged)
        XCTAssertEqual(d.lostPackets, 1)

        let second: [UInt8] = [0x41] + [UInt8](repeating: 9, count: 150)
        done = []
        for p in fragments(of: second, size: 100, seq: &seq, time: 430, markerOnLast: true) { done += d.push(p) }
        XCTAssertEqual(done.count, 1)
        XCTAssertFalse(done[0].isDamaged)
        XCTAssertEqual([UInt8](done[0].nalUnits[0]), second)
    }

    func testALostEndWithoutMarkerDamagesThePictureBeforeTheGap() {
        var d = H264Depacketizer()
        XCTAssertTrue(d.push(packet([0x41, 1], seq: 1, time: 100)).isEmpty)
        // 2 and 3 are lost: they may have belonged to either picture.
        let done = d.push(packet([0x41, 2], seq: 4, time: 430))
        XCTAssertEqual(done.count, 1)
        XCTAssertTrue(done[0].isDamaged)
        XCTAssertEqual(d.lostPackets, 2)
        let next = d.push(packet([0x41, 3], seq: 5, time: 760))
        XCTAssertEqual(next.count, 1)
        XCTAssertTrue(next[0].isDamaged, "the picture right after the gap may have lost its beginning")
        XCTAssertFalse(d.push(packet([0x41, 4], seq: 6, time: 1090)).first?.isDamaged ?? true)
    }

    func testLatePacketsAreLeftOut() {
        var d = H264Depacketizer()
        _ = d.push(packet([0x41, 1], seq: 20, time: 100, marker: true))
        XCTAssertTrue(d.push(packet([0x41, 9], seq: 19, time: 50, marker: true)).isEmpty)
        XCTAssertEqual(d.lostPackets, 0)
        XCTAssertEqual(d.push(packet([0x41, 2], seq: 21, time: 430, marker: true)).count, 1)
    }

    func testSplitsAByteStream() {
        let stream: [UInt8] = [0, 0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 3, 0, 0, 0, 1, 0x65, 4, 0, 5]
        let units = H264Depacketizer.splitByteStream(Data(stream)).map { [UInt8]($0) }
        XCTAssertEqual(units, [[0x67, 1], [0x68, 2, 3], [0x65, 4, 0, 5]])
        XCTAssertTrue(H264Depacketizer.splitByteStream(Data([1, 2, 3, 4])).isEmpty)
    }
}
