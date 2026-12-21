import SwiftUI
import UIKit

@main
struct LayerpeekApp: App {
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if targetEnvironment(macCatalyst)
        MacEvents.listen(for: AppModel.shared)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            DashboardView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            debugNote("Scene phase: \(phase)")
            switch phase {
            case .active:
                model.resume()
            case .background:
                // Not merely paused: the camera sessions are ended on the printers. A printer like the
                // UniFormation GK3 Pro keeps a stream going for ever unless it is told to stop.
                // (On a Mac that is all that ends: the app goes on following what the printers do.)
                model.suspend()
                #if DEBUG && !targetEnvironment(macCatalyst)
                debugCheckInBackground()
                #endif
            default:
                break
            }
        }
        // A look at the printers while the app is not on screen, whenever the system grants one.
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await AppModel.shared.checkInBackground()
        }
    }

    #if DEBUG && !targetEnvironment(macCatalyst)
    /// For trying the look from the background without waiting for the system to grant one (the Simulator
    /// never does): the launch argument `-Layerpeek.debugBackgroundCheck 8` makes one happen that many
    /// seconds after the app has left the screen. Debug builds only.
    private func debugCheckInBackground() {
        let delay = UserDefaults.standard.double(forKey: "Layerpeek.debugBackgroundCheck")
        guard delay > 0 else { return }
        let application = UIApplication.shared
        var token = UIBackgroundTaskIdentifier.invalid
        token = application.beginBackgroundTask(withName: "Debug look from the background") {
            application.endBackgroundTask(token)
            token = .invalid
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await AppModel.shared.checkInBackground()
            if token != .invalid {
                application.endBackgroundTask(token)
                token = .invalid
            }
        }
    }
    #endif
}
