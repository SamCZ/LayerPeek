import Foundation
import Network

/// How the video travels: in UDP datagrams of its own, or inside the RTSP connection.
public enum RTSPTransport: String, Sendable {
    case udp = "UDP"
    case tcp = "TCP"
}

public struct RTSPOptions: Sendable {
    /// The transports to ask for, in this order.
    public var transports: [RTSPTransport] = [.udp, .tcp]
    public var userAgent = "LayerPeek/1.0"
    public var connectTimeout: TimeInterval = 5
    public var requestTimeout: TimeInterval = 6
    /// How long the first packet may take (a camera that was off needs seconds to start).
    public var firstPacketTimeout: TimeInterval = 15
    /// How long the first packet may take over UDP while there is still TCP to try: datagrams that do not
    /// arrive at once usually never do (a firewall, a VPN, a router in between).
    public var udpTrialTimeout: TimeInterval = 3
    /// How long a running stream may fall silent.
    public var stallTimeout: TimeInterval = 4
    /// Gets a line for every request sent and answer received (for finding out why a camera does not play).
    public var trace: (@Sendable (String) -> Void)?

    public init() {}
}

/// The camera accepted the stream and then sent nothing.
struct RTSPSilentStream: Error, LocalizedError {
    let transport: RTSPTransport
    /// Another transport the session was allowed to use and did not get to.
    let untried: RTSPTransport?

    var errorDescription: String? { "the camera accepted the stream but no pictures arrive" }
}

/// One RTSP session with a camera: OPTIONS, DESCRIBE, SETUP, PLAY, and - whatever happens - TEARDOWN.
///
/// Things the printers' cameras need that a stock player does not do:
///
///  - The UniFormation GK3 Pro's server (ireader/media-server) only understands the transport when it is
///    spelled "RTP/AVP/UDP". For "RTP/AVP" - the same thing, and what most players write - it answers 200
///    with a garbage `client_port` and sends the video there. It does not do RTP over TCP at all.
///  - That server starts sending at SETUP, not at PLAY, and keeps a session alive for ever unless it gets a
///    TEARDOWN. So a session is noted in a journal the moment it exists, `close()` always tears it down
///    (on a fresh connection if this one died), and sessions an earlier run left behind are torn down
///    before a new one is set up.
///  - Its answers are sloppy ("CSeq: 5Date: ..."); see `RTSPResponse.cseq`.
///
/// The ELEGOO Jupiter 2 runs LIVE555, which needs none of this. It is asked for UDP first all the same:
/// LIVE555 gives up a stream it carries inside the RTSP connection for good as soon as a write to it blocks
/// for half a second - and a phone's or laptop's Wi-Fi pauses that long now and then. Over UDP the same
/// pause costs a few pictures. TCP is what is left when UDP does not get through.
final class RTSPSession: @unchecked Sendable {
    let url: URL
    private let options: RTSPOptions
    private let journal: RTSPSessionJournal?
    private let queue = DispatchQueue(label: "PrinterKit.rtsp")

    /// Called on the session's queue once the stream is described, before any packet.
    var onDescribed: ((SDPVideoTrack) -> Void)?
    /// Called on the session's queue with every RTP packet of the video.
    var onPacket: ((Data) -> Void)?

    // Set by `open()`; read by the owner after it returned.
    private(set) var track: SDPVideoTrack?
    private(set) var transport: RTSPTransport?
    private(set) var serverName = ""

    private struct Pending {
        let cseq: Int
        let continuation: CheckedContinuation<RTSPResponse, Error>
        let timeout: DispatchWorkItem
    }

    // Everything below is only touched on `queue`.
    private var connection: NWConnection?
    private var connectionUsable = false
    private var parser = RTSPParser()
    private var cseq = 0
    private var pending: [Pending] = []
    private var sessionID: String?
    private var sessionTimeout: TimeInterval = 60
    private var aggregateURL: String
    private var supportsGetParameter = false
    private var receiver: RTPUDPReceiver?
    private var rtpChannel: UInt8 = 0
    private var keepAlive: DispatchSourceTimer?
    private var watchdog: DispatchSourceTimer?
    private var lastPacket = DispatchTime.now()
    private var packetsSeen = false
    private var silenceLimit: TimeInterval = 15
    private var untriedTransport: RTSPTransport?
    private var endResult: Result<Void, Error>?
    private var endWaiter: CheckedContinuation<Void, Error>?

    init(url: URL, options: RTSPOptions, journal: RTSPSessionJournal?) {
        self.url = url
        self.options = options
        self.journal = journal
        aggregateURL = url.absoluteString
    }

    // MARK: - Opening

    /// Connects and gets the stream going. Throws with a sentence that says what went wrong.
    /// Call `close()` afterwards in every case - a session may exist on the camera even when this threw.
    func open() async throws {
        try await connect()
        let base = url.absoluteString

        let hello = try await request("OPTIONS", base)
        let server = hello.value("Server") ?? hello.value("User-Agent") ?? ""
        let methods = (hello.value("Public") ?? "").uppercased()
        await onQueue {
            self.serverName = server
            self.supportsGetParameter = methods.contains("GET_PARAMETER")
        }

        // Sessions an earlier run could not end (see RTSPSessionJournal). Any answer settles it: the
        // session is gone or was never there.
        for stale in journal?.sessions(for: base) ?? [] {
            if (try? await request("TEARDOWN", base, session: stale, timeout: 3)) != nil {
                journal?.remove(session: stale, for: base)
            }
        }

        let describe = try await request("DESCRIBE", base, headers: [("Accept", "application/sdp")])
        guard describe.statusCode == 200 else {
            throw PrinterError("the camera does not describe its stream (\(describe.statusCode) \(describe.reason))")
        }
        guard let track = SDPVideoTrack.parse(describe.bodyText) else {
            throw PrinterError("the camera describes no video stream")
        }
        guard track.codec == "H264" else {
            throw PrinterError("the camera sends \(track.codec.isEmpty ? "an unknown format" : track.codec); this app shows H.264")
        }
        let contentBase = describe.value("Content-Base") ?? describe.value("Content-Location") ?? base
        let trackURL = SDPVideoTrack.resolve(control: track.control, base: contentBase)
        let aggregate = SDPVideoTrack.resolve(control: track.sessionControl, base: contentBase)
        await onQueue {
            self.track = track
            self.aggregateURL = aggregate
            self.onDescribed?(track)
        }

        var candidates = options.transports
        if server.lowercased().contains("ireader") {
            candidates = [.udp] // it refuses RTP over TCP, and a refused attempt can cost one of its viewer slots
        }
        var refusal = "no transport to ask for"
        for (index, candidate) in candidates.enumerated() {
            let header: String
            switch candidate {
            case .udp:
                let ports = try await onQueueThrowing { try self.startReceiver() }
                // "RTP/AVP/UDP", spelled out: see the note on the class.
                header = "RTP/AVP/UDP;unicast;client_port=\(ports)-\(ports + 1)"
            case .tcp:
                header = "RTP/AVP/TCP;unicast;interleaved=0-1"
            }
            let setup = try await request("SETUP", trackURL, headers: [("Transport", header)])
            if setup.statusCode == 200, let session = setup.session {
                journal?.record(session: session.id, for: base)
                let channel = setup.transport["interleaved"]?.split(separator: "-").first.flatMap { UInt8($0) } ?? 0
                let untried = candidate == .udp ? candidates.dropFirst(index + 1).first : nil
                let limit = untried == nil ? options.firstPacketTimeout : options.udpTrialTimeout
                await onQueue {
                    self.sessionID = session.id
                    self.sessionTimeout = session.timeout ?? 60
                    self.transport = candidate
                    self.rtpChannel = channel
                    self.untriedTransport = untried
                    self.silenceLimit = limit
                    self.lastPacket = .now()
                }
                break
            }
            refusal = "\(setup.statusCode) \(setup.reason)"
            await onQueue { self.stopReceiver() }
            if let session = setup.session {
                // Refused, yet it named a session: make sure it does not stay behind.
                _ = try? await request("TEARDOWN", aggregate, session: session.id, timeout: 3)
            }
        }
        guard await onQueue({ self.transport }) != nil else {
            throw PrinterError("the camera refused the stream (\(refusal))")
        }

        let play = try await request("PLAY", aggregate, headers: [("Range", "npt=0.000-")])
        guard play.statusCode == 200 else {
            throw PrinterError("the camera did not start the stream (\(play.statusCode) \(play.reason))")
        }
        await onQueue { self.startTimers() }
    }

    /// Returns when the session was closed or the task cancelled; throws when the stream failed.
    func waitUntilEnd() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    if let result = self.endResult {
                        continuation.resume(with: result)
                    } else {
                        self.endWaiter = continuation
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.success(())) }
        }
    }

    /// Ends the session on the camera (TEARDOWN) and lets go of everything. Safe to call in any state.
    func close() async {
        let (session, usable, target, broken) = await onQueue { () -> (String?, Bool, String, Bool) in
            var broken = false
            if case .failure = self.endResult { broken = true }
            self.finish(.success(()))
            return (self.sessionID, self.connectionUsable, self.aggregateURL, broken)
        }
        if let session {
            var tornDown = false
            // (A stream that broke off inside the connection can have left half a packet behind, which then
            // swallows the answer: the request still arrives, so do not wait long for that answer.)
            if usable, (try? await request("TEARDOWN", target, session: session, timeout: broken ? 1 : 2)) != nil {
                tornDown = true
            }
            if !tornDown {
                // This connection is no good any more; the session can be ended from a new one.
                tornDown = await RTSPSession.tearDown(session: session, url: url, target: target, options: options)
            }
            if tornDown {
                journal?.remove(session: session, for: url.absoluteString)
            }
        }
        await onQueue { self.shutDown() }
    }

    /// Ends a session by its id on a connection of its own.
    static func tearDown(session: String, url: URL, target: String? = nil, options: RTSPOptions = RTSPOptions()) async -> Bool {
        var quick = options
        quick.connectTimeout = 3
        let helper = RTSPSession(url: url, options: quick, journal: nil)
        var done = false
        do {
            try await helper.connect()
            _ = try await helper.request("TEARDOWN", target ?? url.absoluteString, session: session, timeout: 3)
            done = true
        } catch {
            done = false
        }
        await helper.onQueue { helper.shutDown() }
        return done
    }

    // MARK: - Connection

    private func connect() async throws {
        guard let host = url.host, !host.isEmpty, url.scheme?.lowercased() == "rtsp" else {
            throw PrinterError("\"\(url.absoluteString)\" is not an rtsp:// address")
        }
        let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? 554)) ?? 554
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(Int(options.connectTimeout), 1)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        let where_ = "\(host):\(port.rawValue)"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let outcome = Once() // only touched on `queue`
            let settle: (Result<Void, Error>) -> Void = { result in
                guard !outcome.settled else { return }
                outcome.settled = true
                continuation.resume(with: result)
            }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.connectionUsable = true
                    settle(.success(()))
                case .waiting(let error):
                    // Not reachable right now. The system would keep trying; a camera view says so instead.
                    let reason = RTSPSession.describe(error, path: connection.currentPath)
                    if outcome.settled {
                        self?.connectionLost("the connection to the camera broke (\(reason))")
                    } else {
                        settle(.failure(PrinterError("the camera at \(where_) cannot be reached: \(reason)")))
                        connection.cancel()
                    }
                case .failed(let error):
                    let reason = RTSPSession.describe(error, path: connection.currentPath)
                    if outcome.settled {
                        self?.connectionLost("the connection to the camera broke (\(reason))")
                    } else {
                        settle(.failure(PrinterError("the camera at \(where_) cannot be reached: \(reason)")))
                    }
                case .cancelled:
                    settle(.failure(PrinterError("the connection to the camera was closed")))
                    connection.stateUpdateHandler = nil
                default:
                    break
                }
            }
            queue.async {
                self.connection = connection
                connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + self.options.connectTimeout + 0.5) {
                    guard !outcome.settled else { return }
                    settle(.failure(PrinterError("the camera at \(where_) did not answer")))
                    connection.cancel()
                }
            }
        }
        queue.async { self.receive(on: connection) }
    }

    /// Whether a connection attempt has had its answer.
    private final class Once: @unchecked Sendable {
        var settled = false
    }

    private static func describe(_ error: NWError, path: NWPath?) -> String {
        if path?.unsatisfiedReason == .localNetworkDenied {
            return "Local Network access is switched off for this app (Settings > Privacy & Security > Local Network)"
        }
        if case .posix(let code) = error {
            switch code {
            case .ECONNREFUSED: return "nothing is listening there (connection refused)"
            case .ETIMEDOUT: return "no answer"
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EHOSTDOWN: return "the address is not reachable from this network"
            case .ECONNRESET: return "the connection was reset"
            default: break
            }
        }
        return error.localizedDescription
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === connection else { return } // (not one that was let go of)
            if let data, !data.isEmpty {
                self.parser.append(data)
                do {
                    while let item = try self.parser.next() {
                        self.handle(item)
                    }
                } catch {
                    self.connectionLost(error.readable)
                    return
                }
            }
            if let error {
                if self.connectionUsable {
                    self.connectionLost("the connection to the camera broke (\(error.localizedDescription))")
                }
                return
            }
            if isComplete {
                self.connectionLost("the camera closed the connection")
                return
            }
            self.receive(on: connection)
        }
    }

    private func handle(_ item: RTSPInbound) {
        switch item {
        case .interleaved(let channel, let payload):
            guard channel == rtpChannel, transport == .tcp else { return }
            lastPacket = .now()
            packetsSeen = true
            onPacket?(payload)
        case .response(let response):
            options.trace?("<- \(response.statusCode) \(response.reason) [CSeq \(response.value("CSeq") ?? "-")]\(response.value("Session").map { " session \($0)" } ?? "")\(response.value("Transport").map { " transport \($0)" } ?? "")")
            // Matched by its CSeq; an answer without a usable one belongs to the oldest request.
            let index = response.cseq.flatMap { number in pending.firstIndex(where: { $0.cseq == number }) } ?? (pending.isEmpty ? nil : 0)
            guard let index else { return }
            let entry = pending.remove(at: index)
            entry.timeout.cancel()
            entry.continuation.resume(returning: response)
        case .request:
            break
        }
    }

    private func request(_ method: String, _ target: String, headers: [(String, String)] = [], session: String? = nil, timeout: TimeInterval? = nil) async throws -> RTSPResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTSPResponse, Error>) in
            queue.async { [self] in
                guard let connection = self.connection, self.connectionUsable else {
                    continuation.resume(throwing: PrinterError("the connection to the camera is closed"))
                    return
                }
                self.cseq += 1
                let number = self.cseq
                var text = "\(method) \(target) RTSP/1.0\r\nCSeq: \(number)\r\nUser-Agent: \(self.options.userAgent)\r\n"
                if let session = session ?? self.sessionID {
                    text += "Session: \(session)\r\n"
                }
                for (name, value) in headers {
                    text += "\(name): \(value)\r\n"
                }
                text += "\r\n"
                self.options.trace?("-> \(method) \(target) [CSeq \(number)]\((session ?? self.sessionID).map { " session \($0)" } ?? "")\(headers.first(where: { $0.0 == "Transport" }).map { " transport \($0.1)" } ?? "")")

                let timer = DispatchWorkItem { [weak self] in
                    self?.fail(request: number, PrinterError("the camera did not answer (\(method))"))
                }
                self.pending.append(Pending(cseq: number, continuation: continuation, timeout: timer))
                self.queue.asyncAfter(deadline: .now() + (timeout ?? self.options.requestTimeout), execute: timer)
                connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] error in
                    guard let error else { return }
                    self?.queue.async {
                        self?.fail(request: number, PrinterError("the connection to the camera broke (\(error.localizedDescription))"))
                    }
                })
            }
        }
    }

    private func fail(request number: Int, _ error: Error) {
        guard let index = pending.firstIndex(where: { $0.cseq == number }) else { return }
        let entry = pending.remove(at: index)
        entry.timeout.cancel()
        entry.continuation.resume(throwing: error)
    }

    private func failAllPending(_ error: Error) {
        let waiting = pending
        pending.removeAll()
        for entry in waiting {
            entry.timeout.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func connectionLost(_ reason: String) {
        options.trace?("connection lost: \(reason)")
        connectionUsable = false
        failAllPending(PrinterError(reason))
        finish(.failure(PrinterError(reason)))
    }

    // MARK: - While it plays

    /// Opens the UDP ports and returns the RTP one.
    private func startReceiver() throws -> UInt16 {
        stopReceiver()
        let receiver = try RTPUDPReceiver(queue: queue) { [weak self] data in
            guard let self else { return }
            self.lastPacket = .now()
            self.packetsSeen = true
            self.onPacket?(data)
        }
        self.receiver = receiver
        return receiver.rtpPort
    }

    private func stopReceiver() {
        receiver?.stop()
        receiver = nil
    }

    private func startTimers() {
        guard endResult == nil else { return }
        lastPacket = .now()

        // Any request that names the session counts as a sign of life.
        let interval = max(5, min(sessionTimeout / 2, 25))
        let keep = DispatchSource.makeTimerSource(queue: queue)
        keep.schedule(deadline: .now() + interval, repeating: interval)
        keep.setEventHandler { [weak self] in
            guard let self else { return }
            let method = self.supportsGetParameter ? "GET_PARAMETER" : "OPTIONS"
            let target = self.aggregateURL
            Task { [weak self] in _ = try? await self?.request(method, target) }
        }
        keep.resume()
        keepAlive = keep

        let dog = DispatchSource.makeTimerSource(queue: queue)
        dog.schedule(deadline: .now() + 1, repeating: 1)
        dog.setEventHandler { [weak self] in
            guard let self else { return }
            let silent = Double(DispatchTime.now().uptimeNanoseconds &- self.lastPacket.uptimeNanoseconds) / 1_000_000_000
            if !self.packetsSeen, silent > self.silenceLimit {
                self.finish(.failure(RTSPSilentStream(transport: self.transport ?? .udp, untried: self.untriedTransport)))
            } else if self.packetsSeen, silent > self.options.stallTimeout {
                self.finish(.failure(PrinterError("the camera stopped sending pictures")))
            }
        }
        dog.resume()
        watchdog = dog
    }

    private func finish(_ result: Result<Void, Error>) {
        guard endResult == nil else { return }
        endResult = result
        keepAlive?.cancel()
        keepAlive = nil
        watchdog?.cancel()
        watchdog = nil
        if let waiter = endWaiter {
            endWaiter = nil
            waiter.resume(with: result)
        }
    }

    private func shutDown() {
        finish(.success(()))
        sessionID = nil
        stopReceiver()
        connectionUsable = false
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        failAllPending(PrinterError("the connection to the camera is closed"))
        onPacket = nil
        onDescribed = nil
    }

    private func onQueueThrowing<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async {
                continuation.resume(returning: body())
            }
        }
    }
}
