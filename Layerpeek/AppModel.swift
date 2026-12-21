import Observation
import PrinterKit
import SwiftUI
import UIKit

/// The printers the app shows, and whether it is watching them right now.
@MainActor
@Observable
final class AppModel {
    /// The one the app runs with (the system's looks from the background need to find it).
    static let shared = AppModel()

    private(set) var printers: [PrinterViewModel] = []
    /// The printer whose notification was tapped; the overview opens it.
    var requestedPrinter: UUID?

    @ObservationIgnored private var watching = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notifier: StatusNotifier

    private static let storageKey = "Layerpeek.printers"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        notifier = StatusNotifier(defaults: defaults)
        let stored = defaults.data(forKey: AppModel.storageKey).flatMap { try? JSONDecoder().decode([PrinterConfig].self, from: $0) }
        // (A fresh install starts without printers: the overview then offers to add one.)
        printers = (stored ?? []).map { make($0) }
        notifier.onOpen = { [weak self] id in
            self?.open(id)
        }
    }

    /// A notification about this printer was tapped (on a Mac: clicked): the overview shows the printer.
    func open(_ id: UUID) {
        requestedPrinter = id
        #if targetEnvironment(macCatalyst)
        MacEvents.bringUpWindow()
        #endif
    }

    func printer(_ id: UUID) -> PrinterViewModel? {
        printers.first { $0.id == id }
    }

    private func make(_ config: PrinterConfig) -> PrinterViewModel {
        let printer = PrinterViewModel(config: config)
        printer.onStatus = { [weak self, weak printer] status in
            guard let self, let printer else { return }
            self.notifier.observe(status, of: printer)
        }
        return printer
    }

    // MARK: - Watching

    /// Starts following every printer (when the app comes to the front).
    func resume() {
        #if targetEnvironment(macCatalyst)
        windowOnScreen = true
        follow()
        #else
        guard !watching else { return }
        watching = true
        notifier.askPermission()
        for printer in printers {
            printer.start()
        }
        #endif
    }

    /// Stops following the printers and ends their camera sessions (when the app leaves the screen).
    /// The system is asked for the moment this takes.
    ///
    /// On a Mac only the camera sessions end: see "On a Mac" below.
    func suspend() {
        #if targetEnvironment(macCatalyst)
        windowOnScreen = false
        follow()
        #else
        guard watching else { return }
        watching = false
        leaveWord()
        let application = UIApplication.shared
        var token = UIBackgroundTaskIdentifier.invalid
        token = application.beginBackgroundTask(withName: "End camera sessions") {
            application.endBackgroundTask(token)
            token = .invalid
        }
        let leaving = printers
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for printer in leaving {
                    group.addTask { await printer.stop() }
                }
            }
            if token != .invalid {
                application.endBackgroundTask(token)
                token = .invalid
            }
        }
        #endif
    }

    /// Looks at every printer once while the app is not on screen, so that a change is told even then.
    /// The system grants such a look now and then, for about half a minute.
    func checkInBackground() async {
        guard !watching else { return } // on screen every change is seen as it happens
        debugNote("Look from the background: started")
        for printer in printers {
            printer.start(showingCamera: false)
        }
        await withTaskCancellationHandler {
            // Long enough for each printer to say what it is doing, or to be given up on.
            let deadline = Date().addingTimeInterval(12)
            while !watching, !Task.isCancelled, Date() < deadline, printers.contains(where: { !$0.hasReported }) {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            await notifier.settle()
        } onCancel: {
            // The system wants the time back.
            Task { @MainActor in self.notifier.hurry() }
        }
        guard !watching else { return } // the app came to the front meanwhile and carries on from here
        debugNote("Look from the background: \(printers.filter(\.hasReported).count) of \(printers.count) printers answered")
        leaveWord()
        let leaving = printers
        await withTaskGroup(of: Void.self) { group in
            for printer in leaving {
                group.addTask { await printer.stop() }
            }
        }
    }

    /// Before the app stops looking: a notification for the moment each running print should be over, and
    /// a request to the system for the next look.
    private func leaveWord() {
        notifier.scheduleExpected(printers)
        BackgroundRefresh.schedule(soon: printers.contains { $0.status.activity == .printing || $0.status.activity == .paused })
    }

    // MARK: - On a Mac

    #if targetEnvironment(macCatalyst)
    // A Mac does not put an app to rest when its window leaves the screen. So there the printers are
    // followed for as long as the app runs, and what they do is told as it happens, not at the next look.
    // Only the cameras need somebody looking: with the window off the screen their sessions are ended,
    // which also gives the printer its viewer's place back. (Off the screen: minimized, hidden, closed -
    // and the screen gone dark, which a Mac app is told in the same way.)

    @ObservationIgnored private var windowOnScreen = false
    /// Asleep, or being quit: nothing is followed.
    @ObservationIgnored private var resting = false

    /// Brings what is followed in line with whether anybody can be looking.
    private func follow() {
        guard !resting else { return }
        if !watching {
            watching = true
            notifier.askPermission()
        }
        debugNote("Mac: following the printers, cameras \(windowOnScreen ? "shown" : "off")")
        for printer in printers {
            printer.start(showingCamera: windowOnScreen)
            if !windowOnScreen {
                printer.hideCamera()
            }
        }
    }

    /// Stops everything: the Mac is going to sleep, or the app is being quit. The system goes on with that
    /// the moment this returns, so it returns only once the camera sessions on the printers are ended (or
    /// `seconds` have passed: a printer that does not answer must not hold the Mac up).
    func rest(waitingUpTo seconds: Double) {
        resting = true
        guard watching else { return }
        watching = false
        let cameras = printers.compactMap { $0.halt() }
        let ended = DispatchSemaphore(value: 0)
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for camera in cameras {
                    group.addTask { await camera.stop() }
                }
            }
            ended.signal()
        }
        // (Waited for on the spot, not with `await`: ending a session needs nothing from this thread.)
        let outcome = ended.wait(timeout: .now() + seconds)
        debugNote("Mac: at rest, camera sessions \(outcome == .success ? "ended" : "not ended in \(seconds) s")")
    }

    /// The Mac has woken up.
    func wake() {
        guard resting else { return }
        resting = false
        follow()
    }
    #endif

    // MARK: - The list

    func add(_ config: PrinterConfig) {
        let printer = make(config)
        printers.append(printer)
        save()
        if watching { printer.start() }
    }

    func update(_ config: PrinterConfig) {
        guard let printer = printer(config.id) else { return }
        if config.host != printer.config.host || config.kind != printer.config.kind {
            notifier.forget(config.id) // another machine: what the old one was doing says nothing about it
        }
        printer.update(config, restart: watching)
        save()
    }

    func remove(_ id: UUID) {
        guard let index = printers.firstIndex(where: { $0.id == id }) else { return }
        let printer = printers.remove(at: index)
        notifier.forget(id)
        save()
        Task { await printer.stop() }
    }

    func move(from source: IndexSet, to destination: Int) {
        printers.move(fromOffsets: source, toOffset: destination)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(printers.map(\.config)) {
            defaults.set(data, forKey: AppModel.storageKey)
        }
    }
}
