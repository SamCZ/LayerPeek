#if targetEnvironment(macCatalyst)
import UIKit

/// What a Mac tells the app and an iPhone never does.
///
/// An iPhone puts the app to rest when it leaves the screen. A Mac lets it run on, which is what makes the
/// Mac version tell about the printers as things happen - and leaves it to the app to hear when the Mac is
/// about to sleep and when the app is being quit. Both end the camera sessions: the UniFormation GK3 Pro
/// keeps a stream going for ever unless it is told to stop. (The window leaving the screen, and the screen
/// going dark, reach the app as on an iPhone: its scene goes to the background, see `LayerpeekApp`.)
@MainActor
enum MacEvents {
    private static var observers: [NSObjectProtocol] = []
    private static var activity: NSObjectProtocol?

    static func listen(for model: AppModel) {
        guard observers.isEmpty else { return }

        // Left alone, a Mac slows an app down once none of its windows is on screen (App Nap) and may end it
        // without a word (automatic termination). This app is there to tell what the printers do meanwhile.
        // It also asks to be quit properly at log-out rather than cut off, for the sake of the cameras.
        // (The Mac itself still goes to sleep when it wants to.)
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching the printers")

        observe(UIApplication.willTerminateNotification, in: .default) { model.rest(waitingUpTo: 3) }

        // Sleep is AppKit's to tell about. UIKit has no word for it, so AppKit's is asked for by name.
        guard let workspace = (NSClassFromString("NSWorkspace") as AnyObject?)?.value(forKey: "sharedWorkspace") as? NSObject,
              let center = workspace.value(forKey: "notificationCenter") as? NotificationCenter else {
            debugNote("Mac: no word about sleep to be had")
            return
        }
        // (The Mac waits with going to sleep until this has returned, for up to half a minute.)
        observe(Notification.Name("NSWorkspaceWillSleepNotification"), in: center) { model.rest(waitingUpTo: 4) }
        observe(Notification.Name("NSWorkspaceDidWakeNotification"), in: center) { model.wake() }
        #if DEBUG
        rehearse(in: center)
        #endif
    }

    /// `body` runs before the one who posted the notification goes on: that is the point for sleep and for
    /// quitting, where the system waits for exactly that.
    private static func observe(_ name: Notification.Name, in center: NotificationCenter, _ body: @escaping @MainActor () -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
            debugNote("Mac: \(name.rawValue)")
            if Thread.isMainThread {
                MainActor.assumeIsolated(body)
            } else {
                DispatchQueue.main.sync(execute: body)
            }
        })
    }

    /// A notification was clicked. An iPhone brings the app up for that by itself; a Mac app whose window
    /// was closed or minimized stays without one unless it sees to it.
    static func bringUpWindow() {
        // (A moment later: a window the system may be bringing up on its own is there by then, and is not
        // made twice.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let application = UIApplication.shared
            let scenes = application.connectedScenes
            let onScreen = scenes.contains { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
            debugNote("Mac: a notification was clicked, \(onScreen ? "a window is on screen" : scenes.isEmpty ? "no window: opening one" : "the window is away: bringing it back")")
            guard !onScreen else { return }
            // The one there is (minimized) comes back; without any, a new one is made.
            let request = scenes.first.map { UISceneSessionActivationRequest(session: $0.session) } ?? UISceneSessionActivationRequest()
            application.activateSceneSession(for: request) { error in
                debugNote("Mac: no window brought up: \(error)")
            }
        }
    }

    #if DEBUG
    /// For trying the above without putting the Mac to sleep or clicking anything: the launch argument
    /// `-Layerpeek.debugMacEvents "10:NSWorkspaceScreensDidSleepNotification 20:NSWorkspaceScreensDidWakeNotification 30:click"`
    /// posts those notifications that many seconds after the start; `click` stands for a click on a
    /// notification about the first printer. Debug builds only.
    private static func rehearse(in center: NotificationCenter) {
        guard let plan = UserDefaults.standard.string(forKey: "Layerpeek.debugMacEvents") else { return }
        for step in plan.split(separator: " ") {
            let parts = step.split(separator: ":")
            guard parts.count == 2, let delay = Double(parts[0]) else { continue }
            let what = String(parts[1])
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if what == "click" {
                    if let first = AppModel.shared.printers.first { AppModel.shared.open(first.id) }
                } else {
                    center.post(name: Notification.Name(what), object: nil)
                }
            }
        }
    }
    #endif
}
#endif
