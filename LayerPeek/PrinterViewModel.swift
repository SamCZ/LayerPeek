import Observation
import PrinterKit
import SwiftUI
import UIKit

/// One printer as the views see it: what it reports, and its camera.
@MainActor
@Observable
final class PrinterViewModel: Identifiable {
    nonisolated let id: UUID
    private(set) var config: PrinterConfig
    private(set) var status = PrinterStatus()
    private(set) var cameraState = CameraState.off
    private(set) var cameraStats = CameraStats()

    /// The camera's stream; views that show it attach to this.
    private(set) var camera: CameraStream

    /// The request about the job that is under way: sent, and what comes of it not yet seen.
    private(set) var commandInFlight: PrintCommand?
    /// Why the last such request was not carried out. The view shows it and sets it back to nil.
    var commandFailure: CommandFailure?

    struct CommandFailure: Identifiable {
        let id = UUID()
        let command: PrintCommand
        let reason: String
    }

    /// Called with everything the printer reports.
    @ObservationIgnored var onStatus: ((PrinterStatus) -> Void)?
    /// Whether the printer has said what it is doing, or was given up on, since watching began.
    @ObservationIgnored private(set) var hasReported = false

    @ObservationIgnored private var monitor: PrinterMonitor
    @ObservationIgnored private var running = false
    /// Whether the camera is wanted for showing (the app is on screen), not merely for a single picture.
    @ObservationIgnored private var showsCamera = false
    @ObservationIgnored private var pictureRequests = 0
    /// Counts the monitor / camera pairs this printer has had, so that a late word from an old one is ignored.
    @ObservationIgnored private var generation = 0

    init(config: PrinterConfig) {
        id = config.id
        self.config = config
        (monitor, camera) = PrinterViewModel.makeParts(config)
    }

    private static func makeParts(_ config: PrinterConfig) -> (PrinterMonitor, CameraStream) {
        let monitor = PrinterMonitor(config: config)
        // UDP first, the connection itself as the way out. The GK3 Pro's camera only does UDP.
        let transports: [RTSPTransport] = config.kind == .sdcp ? [.udp] : [.udp, .tcp]
        let camera = CameraStream(urlProvider: { try await monitor.cameraURL() }, transports: transports)
        return (monitor, camera)
    }

    // MARK: - Watching

    /// Starts following the printer. Without `showingCamera` (a look from the background) only its state
    /// is followed; the camera then runs just long enough for a picture when one is needed.
    func start(showingCamera: Bool = true) {
        if running {
            // Followed already, without its camera: the app has come to the front.
            if showingCamera, !showsCamera {
                showsCamera = true
                if config.cameraEnabled { camera.start() }
            }
            return
        }
        running = true
        showsCamera = showingCamera
        hasReported = false
        generation += 1
        let generation = self.generation

        monitor.start { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.status = status
                    if !status.reachable || status.hasStatus {
                        self.hasReported = true
                    }
                    self.onStatus?(status)
                }
            }
        }
        camera.onState { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.cameraState = state
                }
            }
        }
        camera.onStats { [weak self] stats in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.cameraStats = stats
                }
            }
        }
        if showingCamera, config.cameraEnabled {
            camera.start()
        }
    }

    /// Stops watching. Returns once the camera session on the printer is ended.
    func stop() async {
        guard let camera = halt() else { return }
        await camera.stop()
        startAgainIfWanted(camera)
    }

    /// Stops watching, all but ending the camera session on the printer: that is left to the caller, who
    /// gets the camera for it (nil when there was nothing to stop). For when there is no time to wait in
    /// the usual way - the Mac is going to sleep, the app is being quit.
    func halt() -> CameraStream? {
        guard running else { return nil }
        running = false
        showsCamera = false
        generation += 1
        monitor.stop()
        cameraState = .off
        return camera
    }

    /// Ends the camera session while the printer's state goes on being followed: nobody can be looking
    /// (the Mac app's window has left the screen). A picture for a notification is still fetched when one
    /// is needed, see `picture`.
    func hideCamera() {
        guard running, showsCamera else { return }
        showsCamera = false
        // (A picture that is being taken right now ends the session itself once it has it.)
        guard pictureRequests == 0 else { return }
        let camera = self.camera
        Task {
            await camera.stop()
            self.startAgainIfWanted(camera)
        }
    }

    /// After a camera was stopped: it may have been asked for again while its session was still being
    /// ended, and a start that came just ahead of the stop was undone by it.
    private func startAgainIfWanted(_ camera: CameraStream) {
        if running, showsCamera, config.cameraEnabled, self.camera === camera {
            camera.start() // (does nothing if it is running)
        }
    }

    /// Ends the camera session and starts a new one.
    func reconnectCamera() {
        guard running, showsCamera, config.cameraEnabled else { return }
        let camera = self.camera
        Task {
            await camera.stop()
            if self.running, self.camera === camera {
                camera.start()
            }
        }
    }

    /// Takes over a changed configuration. The old camera session is ended before a new one begins.
    func update(_ config: PrinterConfig, restart: Bool) {
        guard config != self.config else { return }
        let oldMonitor = monitor
        let oldCamera = camera
        running = false
        showsCamera = false
        generation += 1
        oldMonitor.stop()

        self.config = config
        (monitor, camera) = PrinterViewModel.makeParts(config)
        status = PrinterStatus()
        cameraState = .off
        cameraStats = CameraStats()

        Task {
            await oldCamera.stop()
            if restart, self.config == config {
                self.start()
            }
        }
    }

    // MARK: - The job

    /// What can be asked of the job right now. Only on word from the printer since watching began: what it
    /// was doing before the app left the screen says nothing about now.
    var commands: [PrintCommand] {
        guard running, hasReported else { return [] }
        return config.commands(for: status)
    }

    /// Asks the printer to pause, resume or stop its job. What comes of it shows in the state the printer
    /// reports; when it does not agree, `commandFailure` says why.
    func perform(_ command: PrintCommand) {
        guard commandInFlight == nil else { return }
        guard commands.contains(command) else {
            commandFailure = CommandFailure(command: command, reason: "The printer is no longer doing what this was about.")
            return
        }
        commandInFlight = command
        let monitor = self.monitor
        Task {
            do {
                try await monitor.perform(command)
                // Agreed. The buttons wait until the printer says what it does now, so that nothing is
                // asked of it twice.
                let deadline = Date().addingTimeInterval(8)
                while self.monitor === monitor, self.commands.contains(command), Date() < deadline {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            } catch {
                // (No complaint when the printer reports the thing done all the same: only its answer was lost.)
                if self.monitor === monitor, !self.status.shows(command) {
                    self.commandFailure = CommandFailure(command: command, reason: PrinterViewModel.sentence(error.localizedDescription))
                }
            }
            self.commandInFlight = nil
        }
    }

    /// "the printer did not answer" -> "The printer did not answer."
    private static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        let capitalised = first.uppercased() + text.dropFirst()
        return capitalised.hasSuffix(".") ? capitalised : capitalised + "."
    }

    /// The picture on screen right now.
    func snapshot() -> UIImage? {
        camera.snapshot().map { UIImage(cgImage: $0) }
    }

    /// A picture from the camera for a notification: the one on screen, or - when the camera is not
    /// running, as in a look from the background - one fetched for the purpose, after which the session
    /// on the printer is ended again.
    func picture(waitingUpTo seconds: Double = 8) async -> CGImage? {
        guard running, config.cameraEnabled else { return nil }
        let camera = self.camera
        pictureRequests += 1
        camera.start() // (does nothing while it is running)
        let deadline = Date().addingTimeInterval(seconds)
        var image = camera.snapshot()
        while image == nil, camera.isRunning, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
            image = camera.snapshot()
        }
        pictureRequests -= 1
        if pictureRequests == 0, !showsCamera {
            await camera.stop()
            startAgainIfWanted(camera)
        }
        return image
    }
}
