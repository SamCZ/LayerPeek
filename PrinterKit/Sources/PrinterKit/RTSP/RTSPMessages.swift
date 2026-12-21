import Foundation

/// An answer to an RTSP request.
public struct RTSPResponse: Sendable {
    public struct Header: Sendable {
        public let name: String
        public let value: String
    }

    public let statusCode: Int
    public let reason: String
    public let headers: [Header]
    public let body: Data

    /// The first header of that name (names are not case sensitive).
    public func value(_ name: String) -> String? {
        headers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
    }

    /// The request this answers. Read leniently: the UniFormation GK3 Pro's server leaves out the line
    /// break after it in one of its answers ("CSeq: 5Date: Sun, ...").
    public var cseq: Int? {
        guard let value = value("CSeq") else { return nil }
        let digits = value.drop(while: { $0 == " " }).prefix(while: { $0.isNumber })
        return Int(digits)
    }

    public var bodyText: String { String(decoding: body, as: UTF8.self) }

    /// "Session: 1429877817;timeout=60" -> ("1429877817", 60).
    public var session: (id: String, timeout: TimeInterval?)? {
        guard let value = value("Session") else { return nil }
        let parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let id = parts.first, !id.isEmpty else { return nil }
        var timeout: TimeInterval?
        for part in parts.dropFirst() where part.lowercased().hasPrefix("timeout=") {
            timeout = TimeInterval(part.dropFirst("timeout=".count))
        }
        return (id, timeout)
    }

    /// The parameters of the Transport header, names in lower case ("interleaved" -> "0-1").
    public var transport: [String: String] {
        guard let value = value("Transport") else { return [:] }
        var out: [String: String] = [:]
        for part in value.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = pair.first, !name.isEmpty else { continue }
            out[name.lowercased()] = pair.count > 1 ? pair[1] : ""
        }
        return out
    }
}

/// What arrives on an RTSP connection.
enum RTSPInbound {
    case response(RTSPResponse)
    /// RTP or RTCP carried inside the connection ("$", channel, length, data).
    case interleaved(channel: UInt8, payload: Data)
    /// A request of the server's own (rare); it is read and ignored.
    case request(method: String)
}

/// Takes the bytes of an RTSP connection apart into answers and interleaved packets.
struct RTSPParser {
    private var buffer = Data()
    private var offset = 0

    private static let headerEnd = Data([13, 10, 13, 10])
    /// More than any header block or packet can be; beyond it the stream is taken as broken.
    private static let limit = 4 * 1024 * 1024

    mutating func append(_ data: Data) {
        if offset > 0, offset >= buffer.count / 2 {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        buffer.append(data)
    }

    private var available: Int { buffer.count - offset }

    private func byte(_ index: Int) -> UInt8 {
        buffer[buffer.startIndex + offset + index]
    }

    /// The next complete item, or nil when more bytes are needed.
    mutating func next() throws -> RTSPInbound? {
        while available > 0 {
            let first = byte(0)
            if first == 0x24 { // "$"
                guard available >= 4 else { return nil }
                let length = Int(byte(2)) << 8 | Int(byte(3))
                guard available >= 4 + length else { return nil }
                let channel = byte(1)
                let start = buffer.startIndex + offset + 4
                let payload = buffer.subdata(in: start..<(start + length))
                offset += 4 + length
                return .interleaved(channel: channel, payload: payload)
            }
            // Text starts with a letter ("RTSP/1.0 200 OK", or a request's method); anything else is noise
            // between messages (stray line breaks) and is skipped.
            let isLetter = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A)
            if !isLetter {
                offset += 1
                continue
            }
            let start = buffer.startIndex + offset
            guard let end = buffer.range(of: RTSPParser.headerEnd, in: start..<buffer.endIndex) else {
                if available > RTSPParser.limit { throw PrinterError("the camera sent something that is not RTSP") }
                return nil
            }
            let head = String(decoding: buffer.subdata(in: start..<end.lowerBound), as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let firstLine = lines.removeFirst()
            var headers: [RTSPResponse.Header] = []
            var contentLength = 0
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers.append(.init(name: name, value: value))
                if name.caseInsensitiveCompare("Content-Length") == .orderedSame {
                    contentLength = Int(value.prefix(while: { $0.isNumber })) ?? 0
                }
            }
            guard contentLength >= 0, contentLength <= RTSPParser.limit else { throw PrinterError("the camera sent something that is not RTSP") }
            let headLength = end.upperBound - start
            guard available >= headLength + contentLength else { return nil }
            let body = buffer.subdata(in: end.upperBound..<(end.upperBound + contentLength))
            offset += headLength + contentLength

            let words = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
            if firstLine.hasPrefix("RTSP/"), words.count >= 2, let code = Int(words[1]) {
                return .response(RTSPResponse(statusCode: code, reason: words.count > 2 ? words[2] : "", headers: headers, body: body))
            }
            return .request(method: words.first ?? "")
        }
        return nil
    }
}

/// What a camera's stream description (SDP) says about its video.
public struct SDPVideoTrack: Equatable, Sendable {
    public var payloadType = 96
    /// "H264", in upper case.
    public var codec = ""
    public var clockRate = 90000
    /// `a=control` of the video section: what SETUP is sent for.
    public var control: String?
    /// `a=control` of the whole session.
    public var sessionControl: String?
    /// Format parameters (`a=fmtp`), names in lower case.
    public var parameters: [String: String] = [:]

    /// SPS and PPS when the description carries them ("sprop-parameter-sets", base64, comma separated).
    public var parameterSets: [Data] {
        guard let text = parameters["sprop-parameter-sets"] else { return [] }
        return text.split(separator: ",").compactMap { Data(base64Encoded: String($0).trimmingCharacters(in: .whitespaces)) }
    }

    /// The first video section of an SDP, or nil when it has none.
    public static func parse(_ sdp: String) -> SDPVideoTrack? {
        var track = SDPVideoTrack()
        var section = 0 // 0 = session level, 1 = the first video section, 2 = anything after it
        var found = false
        var payloadTypes: [Int] = []
        var maps: [Int: (codec: String, rate: Int)] = [:]
        var formats: [Int: [String: String]] = [:]

        // (`isNewline`, not a comparison with "\n": to Swift, "\r\n" is one character of its own.)
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("m=") {
                if line.hasPrefix("m=video"), !found {
                    found = true
                    section = 1
                    // m=video 0 RTP/AVP 96
                    payloadTypes = line.split(separator: " ").dropFirst(3).compactMap { Int($0) }
                } else {
                    section = 2
                }
                continue
            }
            guard line.hasPrefix("a=") else { continue }
            let attribute = line.dropFirst(2)
            if attribute.hasPrefix("control:") {
                let value = String(attribute.dropFirst("control:".count)).trimmingCharacters(in: .whitespaces)
                if section == 0 { track.sessionControl = value }
                if section == 1 { track.control = value }
            } else if section == 1, attribute.hasPrefix("rtpmap:") {
                // a=rtpmap:96 H264/90000
                let parts = attribute.dropFirst("rtpmap:".count).split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let type = Int(parts[0]) else { continue }
                let codec = parts[1].split(separator: "/")
                maps[type] = (String(codec.first ?? "").uppercased(), codec.count > 1 ? Int(codec[1]) ?? 90000 : 90000)
            } else if section == 1, attribute.hasPrefix("fmtp:") {
                // a=fmtp:96 profile-level-id=64001f;sprop-parameter-sets=Z2QA...,aO48...
                let parts = attribute.dropFirst("fmtp:".count).split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let type = Int(parts[0]) else { continue }
                var values: [String: String] = [:]
                for entry in parts[1].split(separator: ";") {
                    let pair = entry.split(separator: "=", maxSplits: 1)
                    guard let name = pair.first else { continue }
                    values[name.trimmingCharacters(in: .whitespaces).lowercased()] = pair.count > 1 ? String(pair[1]) : ""
                }
                formats[type] = values
            }
        }
        guard found else { return nil }
        let type = payloadTypes.first(where: { maps[$0] != nil }) ?? payloadTypes.first ?? 96
        track.payloadType = type
        if let map = maps[type] {
            track.codec = map.codec
            track.clockRate = map.rate > 0 ? map.rate : 90000
        }
        track.parameters = formats[type] ?? [:]
        return track
    }

    /// The address a control attribute means, given the address the description came from.
    public static func resolve(control: String?, base: String) -> String {
        guard let control, !control.isEmpty, control != "*" else { return base }
        if control.lowercased().hasPrefix("rtsp://") { return control }
        return base.hasSuffix("/") ? base + control : base + "/" + control
    }
}
