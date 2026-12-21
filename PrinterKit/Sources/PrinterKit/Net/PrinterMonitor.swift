import Foundation

/// Follows one printer for as long as it runs and hands every change to a handler. Read-only on the printer,
/// but for `perform`, which pauses, resumes or stops its job when the user asks for that.
///
///  - ELEGOO HTTP: asks `/info` once and `/status` every three seconds.
///  - SDCP: keeps one control connection open and listens (the printer reports changes on its own), with a
///    sign of life every five seconds and a fresh status / attributes request every ten.
public final class PrinterMonitor: @unchecked Sendable {
    public typealias Handler = @Sendable (PrinterStatus) -> Void

    public let config: PrinterConfig

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var sdcpSession: SDCPSession?

    public init(config: PrinterConfig) {
        self.config = config
    }

    deinit {
        task?.cancel()
    }

    public func start(_ handler: @escaping Handler) {
        stop()
        let config = self.config
        let newTask = Task.detached(priority: .utility) { [weak self] in
            switch config.kind {
            case .elegooHTTP:
                await PrinterMonitor.runElegoo(config: config, handler: handler)
            case .sdcp:
                await PrinterMonitor.runSDCP(config: config, handler: handler) { [weak self] session in
                    self?.setSession(session)
                }
            }
        }
        lock.lock()
        task = newTask
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let oldTask = task
        task = nil
        lock.unlock()
        oldTask?.cancel()
    }

    private func setSession(_ session: SDCPSession?) {
        lock.lock()
        sdcpSession = session
        lock.unlock()
    }

    private var currentSession: SDCPSession? {
        lock.lock()
        defer { lock.unlock() }
        return sdcpSession
    }

    // MARK: - Camera address

    /// Where the printer's camera stream is.
    ///
    /// ELEGOO: the stream is a server of its own at a fixed address; the printer is not asked (asking would
    /// take a login, and a login binds the printer to this device - see `ElegooClient`).
    ///
    /// SDCP: the printer is asked to switch the stream on (Cmd 386), as ChituManager does. When it refuses
    /// because it already counts as many viewers as it allows, the usual address is used all the same: that
    /// count only gates this answer, the stream server itself serves any number - and the count gets stuck
    /// whenever a viewer goes away without saying goodbye, after which the printer would never hand the
    /// address out again.
    public func cameraURL() async throws -> URL {
        if !config.cameraURL.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let url = URL(string: config.cameraURL.trimmingCharacters(in: .whitespaces)), url.scheme?.lowercased() == "rtsp", url.host != nil else {
                throw PrinterError("\"\(config.cameraURL)\" is not an rtsp:// address")
            }
            return url
        }
        guard let fallback = config.kind.defaultCameraURL(host: config.host) else {
            throw PrinterError("\"\(config.host)\" is not an address")
        }
        guard config.kind == .sdcp else { return fallback }

        // Give a monitor that is just starting a moment to get its connection up.
        var session = currentSession
        var waited = 0
        while session == nil, waited < 20, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 150_000_000)
            waited += 1
            session = currentSession
        }
        guard let session else { return fallback }
        do {
            let answer = try await session.request(SDCPCommand.videoStream, dataJSON: "{\"Enable\":1}", timeout: 5)
            if answer.ack == 0, let url = URL(string: answer.videoURL), url.scheme?.lowercased() == "rtsp", url.host != nil {
                return url
            }
        } catch {
            // Not being answered is no reason not to try the usual address.
        }
        return fallback
    }

    // MARK: - The job

    /// Asks the printer to pause, resume or stop the job it is on, over the connection this monitor holds.
    /// Returns once the printer has agreed; what it then does shows in the states it reports.
    ///
    /// Asked once and never again on its own: a request that got no answer may still have arrived.
    public func perform(_ command: PrintCommand) async throws {
        guard config.kind.printControl else {
            throw PrinterError("this printer takes such requests only from the computer that is logged in to it")
        }
        // Give a monitor that is just starting (the app has come back to the front) a moment to connect.
        var session = currentSession
        var waited = 0
        while session == nil, waited < 25, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 150_000_000)
            waited += 1
            session = currentSession
        }
        guard let session else {
            throw PrinterError("there is no connection to the printer right now")
        }
        let answer = try await session.request(SDCPCommand.print(command), timeout: 10)
        guard answer.ack == 0 else {
            throw PrinterError("the printer refused (it answered \(answer.ack))")
        }
        // It reports its new state on its own; asking as well costs nothing.
        try? await session.send(SDCPCommand.status)
    }

    // MARK: - ELEGOO

    private static func runElegoo(config: PrinterConfig, handler: Handler) async {
        let client = ElegooClient(host: config.host)
        var status = PrinterStatus()
        status.address = client.host
        var hasIdentity = false
        var failures = 0
        while !Task.isCancelled {
            do {
                if !hasIdentity {
                    var fresh = PrinterStatus()
                    try await client.loadIdentity(into: &fresh)
                    status = fresh
                    hasIdentity = true
                }
                try await client.loadStatus(into: &status)
                status.reachable = true
                status.error = nil
                failures = 0
            } catch {
                if Task.isCancelled { break }
                failures += 1
                // One lost answer is not "offline": the last known state stays up until the second miss.
                if failures >= 2 || !status.reachable {
                    status.reachable = false
                    status.hasStatus = false
                    status.error = "The printer at \(client.host) did not answer: \(error.readable)"
                    hasIdentity = false
                }
            }
            status.updatedAt = Date()
            handler(status)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    // MARK: - SDCP

    private static func runSDCP(config: PrinterConfig, handler: Handler, sessionChanged: @Sendable (SDCPSession?) -> Void) async {
        var status = PrinterStatus()
        status.address = PrinterConfig.splitHost(config.host).host
        while !Task.isCancelled {
            do {
                let session = try await SDCPSession.open(host: config.host)
                sessionChanged(session)
                status.apply(session.device)
                try await session.send(SDCPCommand.status)
                try await session.send(SDCPCommand.attributes)

                // Signs of life and repeated questions, next to the listening below.
                let keeper = Task {
                    var beats = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if Task.isCancelled { break }
                        beats += 1
                        do {
                            try await session.heartbeat()
                            if beats % 2 == 0 {
                                try await session.send(SDCPCommand.status)
                                try await session.send(SDCPCommand.attributes)
                            }
                            // Asked every ten seconds, so half a minute of silence means the printer is gone.
                            if await session.silence > 30 {
                                await session.close()
                                break
                            }
                        } catch {
                            await session.close()
                            break
                        }
                    }
                }

                var answered = false
                for await event in session.events {
                    switch event {
                    case .status(let s):
                        status.apply(s)
                    case .attributes(let a):
                        status.apply(a)
                    case .error:
                        continue
                    }
                    answered = true
                    status.reachable = true
                    status.error = nil
                    status.updatedAt = Date()
                    handler(status)
                }
                keeper.cancel()
                sessionChanged(nil)
                await session.close()
                if Task.isCancelled { break }
                if !answered {
                    throw PrinterError("the printer did not report its state")
                }
                // The connection went away after working: say so only if it does not come straight back.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                sessionChanged(nil)
                if Task.isCancelled { break }
                status.reachable = false
                status.hasStatus = false
                status.error = "The printer at \(status.address) did not answer: \(error.readable)"
                status.updatedAt = Date()
                handler(status)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        sessionChanged(nil)
    }
}
