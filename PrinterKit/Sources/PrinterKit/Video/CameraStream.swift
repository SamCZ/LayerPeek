import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Something that shows the pictures of a camera stream (a view).
public protocol VideoFrameSink: AnyObject {
    /// A new picture. Called on the stream's decoding queue, not the main thread.
    func show(_ pixelBuffer: CVPixelBuffer)
    /// The stream ended; what is shown is no longer live. Called on the stream's decoding queue.
    func clear()
}

public enum CameraState: Equatable, Sendable {
    case off
    /// Getting there; the text says what is being waited for.
    case connecting(String)
    case live
    /// It failed (the text says how) and is tried again shortly.
    case failed(String)

    public var isLive: Bool { self == .live }
}

public struct CameraStats: Equatable, Sendable {
    public var width = 0
    public var height = 0
    public var framesPerSecond = 0.0
    public var kilobitsPerSecond = 0.0
    public var lostPackets = 0
    /// Pictures that could not be shown: damaged in transit, or waiting for the next complete one.
    public var droppedFrames = 0
    public var transport = ""
    /// The device's video chip does the decoding (otherwise: software, as in the iOS Simulator).
    public var hardwareDecoding = false
    public var server = ""
    public var url = ""

    public init() {}
}

/// A printer's live camera: finds the stream, receives and decodes it, hands the pictures to the views
/// that show it, and starts over when it breaks. `stop()` ends the session on the printer properly.
public final class CameraStream: @unchecked Sendable {
    public typealias URLProvider = @Sendable () async throws -> URL

    private let urlProvider: URLProvider
    private let options: RTSPOptions
    private let journal: RTSPSessionJournal?
    private let work = DispatchQueue(label: "PrinterKit.camera.decode", qos: .userInteractive)

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// A run that was told to stop and has not finished ending its session yet.
    private var stopping: Task<Void, Never>?
    private var sinks: [ObjectIdentifier: WeakSink] = [:]
    private var stateHandler: (@Sendable (CameraState) -> Void)?
    private var statsHandler: (@Sendable (CameraStats) -> Void)?
    private var currentState = CameraState.off
    private var lastFrame: CVPixelBuffer?
    /// The transports in the order to ask for them. Starts as given; when UDP turns out not to get through
    /// TCP moves to the front, and stays there for as long as this object lives.
    private var transportOrder: [RTSPTransport]

    private struct WeakSink {
        weak var sink: VideoFrameSink?
    }

    public init(urlProvider: @escaping URLProvider, transports: [RTSPTransport], journal: RTSPSessionJournal? = .shared,
                trace: (@Sendable (String) -> Void)? = nil) {
        self.urlProvider = urlProvider
        var options = RTSPOptions()
        options.transports = transports
        options.trace = trace
        self.options = options
        self.journal = journal
        transportOrder = transports
    }

    /// Called with every change of state (on no particular thread).
    public func onState(_ handler: (@Sendable (CameraState) -> Void)?) {
        lock.lock()
        stateHandler = handler
        let state = currentState
        lock.unlock()
        handler?(state)
    }

    /// Called about once a second while the stream is live (on no particular thread).
    public func onStats(_ handler: (@Sendable (CameraStats) -> Void)?) {
        lock.lock()
        statsHandler = handler
        lock.unlock()
    }

    public var state: CameraState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil
    }

    public func add(sink: VideoFrameSink) {
        lock.lock()
        sinks[ObjectIdentifier(sink)] = WeakSink(sink: sink)
        let frame = lastFrame
        lock.unlock()
        if let frame {
            work.async { sink.show(frame) } // a view that joins late does not start black
        }
    }

    public func remove(sink: VideoFrameSink) {
        lock.lock()
        sinks[ObjectIdentifier(sink)] = nil
        lock.unlock()
    }

    /// The picture shown last, for saving or sharing.
    public func snapshot() -> CGImage? {
        lock.lock()
        let frame = lastFrame
        lock.unlock()
        guard let frame else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame, options: nil, imageOut: &image)
        return image
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard task == nil else { return }
        // A stop that is still saying goodbye to the camera is waited for first: one session at a time.
        let ending = stopping
        task = Task.detached(priority: .userInitiated) { [weak self] in
            await ending?.value
            await self?.run()
        }
    }

    /// Stops and waits until the session on the printer is ended.
    public func stop() async {
        let running: Task<Void, Never>? = lock.withLock {
            let running = task
            task = nil
            if let running { stopping = running }
            return running ?? stopping
        }
        guard let running else { return }
        running.cancel()
        await running.value
        lock.withLock {
            if stopping == running { stopping = nil }
        }
    }

    // MARK: - The loop

    private func run() async {
        var attempt = 0
        // Why there is no picture, while that has been so since the start or the last break: it stays up
        // during the attempts that follow, instead of flickering between "connecting" and the reason.
        var standing = false
        while !Task.isCancelled {
            if !standing {
                publish(.connecting(attempt == 0 ? "Connecting" : "Reconnecting"))
            }
            let quiet = standing
            let pipeline = Pipeline(owner: self)
            var session: RTSPSession?
            var failure = "the stream ended"
            var otherTransport: RTSPTransport?
            do {
                let url = try await urlProvider()
                try Task.checkCancellation()
                var attemptOptions = options
                attemptOptions.transports = lock.withLock { transportOrder }
                let opened = RTSPSession(url: url, options: attemptOptions, journal: journal)
                session = opened
                opened.onDescribed = { [weak self] track in
                    pipeline.configure(track)
                    // (Said here, ahead of the first packet, so it can never overwrite "live".)
                    if !quiet {
                        self?.publish(.connecting("Waiting for the first picture"))
                    }
                }
                opened.onPacket = { data in pipeline.receive(data) }
                try await opened.open()
                pipeline.opened(transport: opened.transport?.rawValue ?? "", server: opened.serverName, url: url.absoluteString)
                try await opened.waitUntilEnd()
            } catch is CancellationError {
                // stopped
            } catch let silent as RTSPSilentStream {
                otherTransport = silent.untried
                failure = silent.readable
                if silent.transport == .udp {
                    #if targetEnvironment(simulator)
                    failure += " (in the Simulator the Mac's firewall may be holding them back: System Settings > Network > Firewall > Options, allow incoming connections for this app)"
                    #else
                    failure += " (the camera sends them over UDP: something between it and this device is not letting them through)"
                    #endif
                }
            } catch {
                failure = error.readable
            }
            let wasLive = pipeline.finish()
            await session?.close() // ends the session on the printer, however we got here
            clearSinks()
            if Task.isCancelled { break }

            if let otherTransport {
                // Nothing arrived over UDP and the camera has another way: use that from now on.
                lock.withLock {
                    transportOrder.removeAll { $0 == otherTransport }
                    transportOrder.insert(otherTransport, at: 0)
                }
                continue
            }
            publish(.failed(failure.prefix(1).uppercased() + failure.dropFirst()))
            standing = true
            attempt = wasLive ? 1 : attempt + 1
            let delay = min(pow(2.0, Double(min(attempt, 4))), 15)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        publish(.off)
    }

    private func publish(_ state: CameraState) {
        lock.lock()
        let changed = currentState != state
        currentState = state
        let handler = stateHandler
        lock.unlock()
        if changed { handler?(state) }
    }

    fileprivate func publish(_ stats: CameraStats) {
        lock.lock()
        let handler = statsHandler
        lock.unlock()
        handler?(stats)
    }

    /// On the decoding queue.
    fileprivate func deliver(_ frame: CVPixelBuffer, first: Bool) {
        lock.lock()
        lastFrame = frame
        let targets = sinks.values.compactMap(\.sink)
        lock.unlock()
        for target in targets {
            target.show(frame)
        }
        if first {
            publish(.live)
        }
    }

    private func clearSinks() {
        lock.lock()
        lastFrame = nil
        let targets = sinks.values.compactMap(\.sink)
        lock.unlock()
        work.async {
            for target in targets {
                target.clear()
            }
        }
    }

    // MARK: - From packets to pictures

    /// One connection's worth of state: packets come in on the RTSP session's queue, pictures are decoded
    /// on the stream's own queue so that a slow decoder never holds up receiving.
    private final class Pipeline: @unchecked Sendable {
        private weak var owner: CameraStream?
        private let work: DispatchQueue

        // Touched on the RTSP session's queue only.
        private var depacketizer = H264Depacketizer()
        private var payloadType: UInt8?
        private var clockRate = 90000
        private var bytes = 0
        private var statsSince = DispatchTime.now()
        private var framesAtLastStats = 0

        // Shared between the queues.
        private let lock = NSLock()
        private var backlog = 0
        private var finished = false
        private var produced = 0
        private var stats = CameraStats()

        // Touched on the decoding queue only.
        private let decoder = H264Decoder()
        private var skipToKeyframe = false

        init(owner: CameraStream) {
            self.owner = owner
            work = owner.work
            decoder.output = { [weak self] image, _ in
                self?.decoded(image)
            }
        }

        func configure(_ track: SDPVideoTrack) {
            payloadType = UInt8(clamping: track.payloadType)
            clockRate = track.clockRate
            let sets = track.parameterSets
            work.async { self.decoder.setParameterSets(sets) }
        }

        func opened(transport: String, server: String, url: String) {
            lock.lock()
            stats.transport = transport
            stats.server = server
            stats.url = url
            lock.unlock()
        }

        func receive(_ data: Data) {
            guard let packet = RTPPacket(data) else { return }
            if let payloadType, packet.payloadType != payloadType { return }
            bytes += data.count
            for unit in depacketizer.push(packet) {
                lock.lock()
                backlog += 1
                lock.unlock()
                let rate = clockRate
                work.async { self.decode(unit, clockRate: rate) }
            }
            reportIfDue()
        }

        private func decode(_ unit: H264AccessUnit, clockRate: Int) {
            lock.lock()
            backlog -= 1
            let waiting = backlog
            let done = finished
            lock.unlock()
            guard !done else { return }
            // More than a second behind: catch up at the next picture that needs nothing before it.
            if waiting > 30 { skipToKeyframe = true }
            if skipToKeyframe {
                guard unit.isKeyframe, !unit.isDamaged else {
                    lock.lock()
                    stats.droppedFrames += 1
                    lock.unlock()
                    return
                }
                skipToKeyframe = false
            }
            let outcome = decoder.decode(unit, clockRate: clockRate)
            lock.lock()
            stats.hardwareDecoding = decoder.usesHardware
            // (What is held back before the very first picture was not dropped, it was never due.)
            if outcome == .dropped || (outcome == .waiting && produced > 0) {
                stats.droppedFrames += 1
            }
            lock.unlock()
        }

        private func decoded(_ image: CVPixelBuffer) {
            lock.lock()
            let done = finished
            produced += 1
            let first = produced == 1
            stats.width = CVPixelBufferGetWidth(image)
            stats.height = CVPixelBufferGetHeight(image)
            lock.unlock()
            guard !done else { return }
            owner?.deliver(image, first: first)
        }

        private func reportIfDue() {
            let now = DispatchTime.now()
            let elapsed = Double(now.uptimeNanoseconds &- statsSince.uptimeNanoseconds) / 1_000_000_000
            guard elapsed >= 1 else { return }
            lock.lock()
            let frames = produced
            stats.framesPerSecond = Double(frames - framesAtLastStats) / elapsed
            stats.kilobitsPerSecond = Double(bytes) * 8 / 1000 / elapsed
            stats.lostPackets = depacketizer.lostPackets
            let snapshot = stats
            lock.unlock()
            framesAtLastStats = frames
            bytes = 0
            statsSince = now
            if frames > 0 {
                owner?.publish(snapshot)
            }
        }

        /// No more pictures from this connection. Returns whether it ever showed one.
        func finish() -> Bool {
            lock.lock()
            finished = true
            let shown = produced > 0
            lock.unlock()
            return shown
        }
    }
}
