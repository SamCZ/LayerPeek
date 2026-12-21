import XCTest
@testable import PrinterKit

final class RTSPMessagesTests: XCTestCase {
    /// What the ELEGOO Jupiter 2 (LIVE555) answers to DESCRIBE.
    static let jupiterSDP = "v=0\r\no=- 1795994606519682 1 IN IP4 192.168.10.50\r\ns=LIVE555 Streaming Media v2019.02.27\r\ni=LIVE555 Streaming Media v2019.02.27\r\nt=0 0\r\na=tool:LIVE555 Streaming Media v2019.02.27\r\na=type:broadcast\r\na=control:*\r\na=range:npt=0-\r\na=x-qt-text-nam:LIVE555 Streaming Media v2019.02.27\r\na=x-qt-text-inf:LIVE555 Streaming Media v2019.02.27\r\nm=video 0 RTP/AVP 96\r\nc=IN IP4 0.0.0.0\r\nb=AS:500\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 profile-level-id=64001f;sprop-parameter-sets=Z2QAH6w7UCgC3QgAAAMACAAAAwHkIA==,aO484QBCQgCEhARMUhuTxXyfk/k/J8nm5MkkLCJCkJyeT6/J/X5PrycmpMA=\r\na=x-dimensions:1280,720\r\na=control:track1\r\n"
    /// What the UniFormation GK3 Pro (ireader/media-server) answers.
    static let gk3SDP = "v=0\r\no=- 419325115 1 IN IP4 192.168.10.51\r\nt=0 0 \r\na=control:*\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/9000\r\na=control:track0\r\n"

    private func items(_ parser: inout RTSPParser) throws -> [RTSPInbound] {
        var out: [RTSPInbound] = []
        while let item = try parser.next() { out.append(item) }
        return out
    }

    func testDescriptionOfTheJupiter() {
        let track = SDPVideoTrack.parse(RTSPMessagesTests.jupiterSDP)
        XCTAssertNotNil(track)
        XCTAssertEqual(track?.codec, "H264")
        XCTAssertEqual(track?.payloadType, 96)
        XCTAssertEqual(track?.clockRate, 90000)
        XCTAssertEqual(track?.control, "track1")
        XCTAssertEqual(track?.sessionControl, "*")
        let sets = track?.parameterSets ?? []
        XCTAssertEqual(sets.count, 2)
        XCTAssertEqual(sets.first?.first, 0x67, "the first is the sequence parameter set")
        XCTAssertEqual(sets.last?.first, 0x68, "the second is the picture parameter set")
    }

    func testDescriptionOfTheGK3() {
        let track = SDPVideoTrack.parse(RTSPMessagesTests.gk3SDP)
        XCTAssertEqual(track?.codec, "H264")
        XCTAssertEqual(track?.clockRate, 9000)
        XCTAssertEqual(track?.control, "track0")
        XCTAssertEqual(track?.parameterSets.count, 0, "this camera sends them in the stream only")
    }

    func testDescriptionWithOtherLineEndsAndNoVideo() {
        XCTAssertEqual(SDPVideoTrack.parse(RTSPMessagesTests.gk3SDP.replacingOccurrences(of: "\r\n", with: "\n"))?.control, "track0")
        XCTAssertNil(SDPVideoTrack.parse("v=0\r\nm=audio 0 RTP/AVP 0\r\n"))
        // Audio in front of the video, and a second video section that does not count.
        let both = "v=0\r\nm=audio 0 RTP/AVP 97\r\na=rtpmap:97 MPEG4-GENERIC/44100\r\na=control:a\r\nm=video 0 RTP/AVP 98\r\na=rtpmap:98 H265/90000\r\na=control:v\r\nm=video 0 RTP/AVP 99\r\na=control:w\r\n"
        let track = SDPVideoTrack.parse(both)
        XCTAssertEqual(track?.codec, "H265")
        XCTAssertEqual(track?.payloadType, 98)
        XCTAssertEqual(track?.control, "v")
    }

    func testControlAddresses() {
        XCTAssertEqual(SDPVideoTrack.resolve(control: "track1", base: "rtsp://192.168.10.50:8554/camera/"), "rtsp://192.168.10.50:8554/camera/track1")
        XCTAssertEqual(SDPVideoTrack.resolve(control: "track0", base: "rtsp://192.168.10.51:554/video"), "rtsp://192.168.10.51:554/video/track0")
        XCTAssertEqual(SDPVideoTrack.resolve(control: "*", base: "rtsp://h/video"), "rtsp://h/video")
        XCTAssertEqual(SDPVideoTrack.resolve(control: nil, base: "rtsp://h/video"), "rtsp://h/video")
        XCTAssertEqual(SDPVideoTrack.resolve(control: "rtsp://other/x", base: "rtsp://h/video"), "rtsp://other/x")
    }

    func testAnAnswerArrivingInPieces() throws {
        let text = "RTSP/1.0 200 OK\r\nCSeq: 2\r\nDate: Sun, Dec 06 2026 12:54:12 GMT\r\nContent-Base: rtsp://192.168.10.50:8554/camera/\r\nContent-Type: application/sdp\r\nContent-Length: \(RTSPMessagesTests.jupiterSDP.utf8.count)\r\n\r\n" + RTSPMessagesTests.jupiterSDP
        let bytes = Data(text.utf8)
        var parser = RTSPParser()
        var found: [RTSPInbound] = []
        var index = 0
        while index < bytes.count { // seven bytes at a time
            let end = min(index + 7, bytes.count)
            parser.append(bytes.subdata(in: index..<end))
            found += try items(&parser)
            index = end
        }
        XCTAssertEqual(found.count, 1)
        guard case .response(let response)? = found.first else { return XCTFail("not an answer") }
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.reason, "OK")
        XCTAssertEqual(response.cseq, 2)
        XCTAssertEqual(response.value("content-base"), "rtsp://192.168.10.50:8554/camera/")
        XCTAssertEqual(response.bodyText, RTSPMessagesTests.jupiterSDP)
    }

    func testVideoInsideTheConnectionAroundAnAnswer() throws {
        var bytes = Data([0x24, 0, 0, 3, 0xA, 0xB, 0xC])
        bytes.append(Data("RTSP/1.0 200 OK\r\nCSeq: 7\r\nSession: B5F8E6DC;timeout=65\r\n\r\n".utf8))
        bytes.append(Data([0x24, 1, 0, 2, 0xD, 0xE, 0x24, 0, 0, 1])) // the last one is still missing its byte
        var parser = RTSPParser()
        parser.append(bytes)
        var found = try items(&parser)
        XCTAssertEqual(found.count, 3)
        guard case .interleaved(let channel, let payload) = found[0] else { return XCTFail() }
        XCTAssertEqual(channel, 0)
        XCTAssertEqual([UInt8](payload), [0xA, 0xB, 0xC])
        guard case .response(let response) = found[1] else { return XCTFail() }
        XCTAssertEqual(response.session?.id, "B5F8E6DC")
        XCTAssertEqual(response.session?.timeout, 65)
        guard case .interleaved(let second, _) = found[2] else { return XCTFail() }
        XCTAssertEqual(second, 1)

        parser.append(Data([0xF]))
        found = try items(&parser)
        XCTAssertEqual(found.count, 1)
        guard case .interleaved(_, let last) = found[0] else { return XCTFail() }
        XCTAssertEqual([UInt8](last), [0xF])
    }

    /// The GK3 Pro's server forgets the line break after CSeq in its answer to TEARDOWN, and puts a space
    /// into its Session header in the answer to PLAY.
    func testSloppyAnswers() throws {
        var parser = RTSPParser()
        parser.append(Data("RTSP/1.0 200 OK\r\nCSeq: 5Date: Sun, 06 Dec 2026 12:52:38 GMT\r\nSession: 37215651;timeout=60\r\n\r\n".utf8))
        parser.append(Data("RTSP/1.0 200 OK\r\nCSeq: 4\r\nData: Sun, 06 Dec 2026 12:52:38 GMT\r\nSession: 37215651; timeout=60\r\nRTP-Info: url=rtsp://192.168.10.51:554/video/track0;seq=0;rtptime=0\r\n\r\n".utf8))
        let found = try items(&parser)
        XCTAssertEqual(found.count, 2)
        guard case .response(let teardown) = found[0], case .response(let play) = found[1] else { return XCTFail() }
        XCTAssertEqual(teardown.cseq, 5)
        XCTAssertEqual(teardown.session?.id, "37215651")
        XCTAssertEqual(play.cseq, 4)
        XCTAssertEqual(play.session?.id, "37215651")
        XCTAssertEqual(play.session?.timeout, 60)
    }

    func testTransportParameters() throws {
        var parser = RTSPParser()
        parser.append(Data("RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: RTP/AVP/TCP;unicast;destination=192.168.10.20;source=192.168.10.50;interleaved=2-3\r\nSession: A\r\n\r\n".utf8))
        guard case .response(let response)? = try parser.next() else { return XCTFail() }
        XCTAssertEqual(response.transport["interleaved"], "2-3")
        XCTAssertEqual(response.transport["source"], "192.168.10.50")
        XCTAssertEqual(response.transport["unicast"], "")
        XCTAssertNil(response.session?.timeout)
    }

    func testRequestsOfTheServerAndNoiseAreSteppedOver() throws {
        var parser = RTSPParser()
        parser.append(Data("\r\n\r\nOPTIONS rtsp://x RTSP/1.0\r\nCSeq: 9\r\n\r\nRTSP/1.0 454 Session Not Found\r\nCSeq: 1\r\n\r\n".utf8))
        let found = try items(&parser)
        XCTAssertEqual(found.count, 2)
        guard case .request(let method) = found[0], case .response(let response) = found[1] else { return XCTFail() }
        XCTAssertEqual(method, "OPTIONS")
        XCTAssertEqual(response.statusCode, 454)
        XCTAssertEqual(response.reason, "Session Not Found")
    }

    func testJournalRemembersOpenSessions() {
        let journal = RTSPSessionJournal(defaults: nil)
        let url = "rtsp://192.168.10.51:554/video"
        journal.record(session: "111", for: url)
        journal.record(session: "222", for: url)
        journal.record(session: "111", for: url)
        XCTAssertEqual(journal.sessions(for: url).sorted(), ["111", "222"])
        XCTAssertTrue(journal.sessions(for: "rtsp://other/").isEmpty)
        journal.remove(session: "111", for: url)
        XCTAssertEqual(journal.sessions(for: url), ["222"])
        journal.remove(session: "222", for: url)
        XCTAssertTrue(journal.sessions(for: url).isEmpty)
    }

    func testJournalSurvivesARestart() {
        let name = "PrinterKitTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        RTSPSessionJournal(defaults: defaults).record(session: "37215651", for: "rtsp://192.168.10.51:554/video")
        XCTAssertEqual(RTSPSessionJournal(defaults: defaults).sessions(for: "rtsp://192.168.10.51:554/video"), ["37215651"])
    }
}
