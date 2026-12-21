import Foundation

/// An open control connection to one SDCP printer (ws://<address>:3030/websocket).
///
/// The printer pushes status and attributes on its own; `events` hands them on. `request` sends a command
/// and waits for the answer that carries its id.
public actor SDCPSession {
    public static let port = 3030

    public enum Event: Sendable {
        case status(SDCPStatus)
        case attributes(SDCPAttributes)
        case error(Int)
    }

    public nonisolated let device: SDCPDevice
    /// Ends when the connection is gone.
    public nonisolated let events: AsyncStream<Event>

    private let task: URLSessionWebSocketTask
    private let eventsContinuation: AsyncStream<Event>.Continuation
    private var pending: [String: CheckedContinuation<SDCPAnswer, Error>] = [:]
    private var pendingCommands: [String: Int] = [:]
    private var receiveLoop: Task<Void, Never>?
    private var closed = false
    private var lastHeard = Date()

    private static let urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Finds the printer (UDP) and opens the control connection.
    public static func open(host: String) async throws -> SDCPSession {
        let address = PrinterConfig.splitHost(host).host
        let device = try await SDCPDiscovery.identify(host: address)
        guard device.isV3 else {
            throw PrinterError("the printer at \(address) speaks SDCP \(device.protocolVersion), this app speaks V3.0.0")
        }
        guard let url = URL(string: "ws://\(address):\(SDCPSession.port)/websocket") else {
            throw PrinterError("\"\(address)\" is not an address")
        }
        let session = SDCPSession(device: device, url: url)
        await session.start()
        return session
    }

    private init(device: SDCPDevice, url: URL) {
        self.device = device
        task = SDCPSession.urlSession.webSocketTask(with: url)
        (events, eventsContinuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
    }

    private func start() {
        task.resume()
        let task = self.task
        receiveLoop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    switch message {
                    case .string(let text): await self.handle(text)
                    case .data(let data): await self.handle(String(decoding: data, as: UTF8.self))
                    @unknown default: break
                    }
                } catch {
                    await self?.shutDown(reason: error.readable)
                    return
                }
            }
        }
    }

    private func handle(_ text: String) {
        lastHeard = Date()
        guard let message = SDCPMessages.parseMessage(text) else { return } // "pong" and the like
        switch message {
        case .status(let status):
            eventsContinuation.yield(.status(status))
        case .attributes(let attributes):
            eventsContinuation.yield(.attributes(attributes))
        case .error(let code):
            eventsContinuation.yield(.error(code))
        case .response(let answer):
            // The answer carries the request's id; firmware that leaves it out is matched by the command.
            var key: String? = answer.requestID.isEmpty ? nil : answer.requestID
            if key == nil {
                key = pendingCommands.first(where: { $0.value == answer.cmd })?.key
            }
            if let key, let continuation = pending.removeValue(forKey: key) {
                pendingCommands[key] = nil
                continuation.resume(returning: answer)
            }
        case .notice:
            break
        }
    }

    /// Seconds since the printer last sent anything.
    public var silence: TimeInterval { Date().timeIntervalSince(lastHeard) }

    public var isOpen: Bool { !closed }

    /// Sends a command without waiting for its answer (status and attributes arrive as events).
    public func send(_ cmd: Int, dataJSON: String = "{}") async throws {
        guard !closed else { throw PrinterError("the connection to the printer is closed") }
        let text = SDCPMessages.makeRequest(device: device, cmd: cmd, dataJSON: dataJSON, requestID: SDCPMessages.makeID(), timeStampMs: SDCPSession.nowMs())
        try await task.send(.string(text))
    }

    /// Sends a command and waits for its answer. An answer with `ack != 0` is still an answer.
    public func request(_ cmd: Int, dataJSON: String = "{}", timeout: TimeInterval = 6) async throws -> SDCPAnswer {
        guard !closed else { throw PrinterError("the connection to the printer is closed") }
        let requestID = SDCPMessages.makeID()
        let text = SDCPMessages.makeRequest(device: device, cmd: cmd, dataJSON: dataJSON, requestID: requestID, timeStampMs: SDCPSession.nowMs())

        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.fail(requestID, PrinterError("the printer did not answer"))
        }
        defer { timer.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            pending[requestID] = continuation
            pendingCommands[requestID] = cmd
            let task = self.task
            Task { [weak self] in
                do {
                    try await task.send(.string(text))
                } catch {
                    await self?.fail(requestID, PrinterError("the connection to the printer broke (\(error.readable))"))
                }
            }
        }
    }

    private func fail(_ requestID: String, _ error: Error) {
        pendingCommands[requestID] = nil
        pending.removeValue(forKey: requestID)?.resume(throwing: error)
    }

    /// Keeps an idle connection open (ChituManager sends an empty text message every five seconds).
    public func heartbeat() async throws {
        guard !closed else { throw PrinterError("the connection to the printer is closed") }
        try await task.send(.string(""))
    }

    public func close() {
        shutDown(reason: "closed")
    }

    private func shutDown(reason: String) {
        guard !closed else { return }
        closed = true
        receiveLoop?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        let waiting = pending
        pending.removeAll()
        pendingCommands.removeAll()
        for continuation in waiting.values {
            continuation.resume(throwing: PrinterError("the connection to the printer is gone (\(reason))"))
        }
        eventsContinuation.finish()
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
