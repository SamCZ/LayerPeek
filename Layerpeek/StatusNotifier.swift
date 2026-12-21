import BackgroundTasks
import PrinterKit
import UIKit
import UserNotifications

/// Tells the user, with a notification and a picture from the camera, when a printer starts doing
/// something else: a print begins, pauses, goes on, ends.
///
/// What each printer was last seen doing is kept between runs, so a change that happened while the app was
/// not looking is told at the next look.
@MainActor
final class StatusNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// The printer whose notification the user tapped.
    var onOpen: ((UUID) -> Void)?

    private let center = UNUserNotificationCenter.current()
    private let defaults: UserDefaults
    private var tracker: StatusChangeTracker
    /// Notifications being put together (a picture may take a moment).
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var asked = false

    private static let storageKey = "Layerpeek.lastSeen"
    private nonisolated static let printerKey = "printer"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        tracker = defaults.data(forKey: StatusNotifier.storageKey).flatMap { try? JSONDecoder().decode(StatusChangeTracker.self, from: $0) } ?? StatusChangeTracker()
        super.init()
        center.delegate = self
    }

    /// Asks, once, whether the app may show notifications.
    func askPermission() {
        guard !asked else { return }
        asked = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: - Changes

    /// Everything a printer reports passes through here.
    func observe(_ status: PrinterStatus, of printer: PrinterViewModel) {
        let before = tracker
        let change = tracker.observe(status, printer: printer.id)
        if tracker != before { save() }
        guard let change else { return }
        let id = UUID()
        pending[id] = Task { [weak printer] in
            if let printer {
                await announce(change, status: status, printer: printer)
            }
            pending[id] = nil
        }
    }

    func forget(_ printer: UUID) {
        tracker.forget(printer)
        save()
        cancelExpected([printer])
    }

    /// Returns once every notification that was being put together has been handed to the system.
    func settle() async {
        while let task = pending.values.first {
            await task.value
        }
    }

    /// No more time for pictures: what is being put together goes out as it is.
    func hurry() {
        for task in pending.values {
            task.cancel()
        }
    }

    private func announce(_ change: StatusChange, status: PrinterStatus, printer: PrinterViewModel) async {
        let content = UNMutableNotificationContent()
        content.title = printer.config.name
        content.body = change.sentence(status)
        content.sound = .default
        content.threadIdentifier = printer.id.uuidString
        content.userInfo = [StatusNotifier.printerKey: printer.id.uuidString]
        let image = await printer.picture()
        if let image, let attachment = StatusNotifier.attachment(image) {
            content.attachments = [attachment]
        }
        debugNote("Notification \"\(content.body)\": picture \(image == nil ? "none" : "\(image!.width)x\(image!.height)"), attached \(content.attachments.count)")
        // What the printer says takes the place of what was only expected of it.
        let expected = StatusNotifier.expectedIdentifier(printer.id)
        center.removePendingNotificationRequests(withIdentifiers: [expected])
        center.removeDeliveredNotifications(withIdentifiers: [expected])
        do {
            try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } catch {
            debugNote("Notification not accepted: \(error)")
        }
    }

    private static func attachment(_ image: CGImage) -> UNNotificationAttachment? {
        guard let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) else { return nil }
        // (The system moves the file into its own store.)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camera-\(UUID().uuidString).jpg")
        do {
            try data.write(to: url)
            return try UNNotificationAttachment(identifier: "camera", url: url)
        } catch {
            debugNote("Picture not attached: \(error)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(tracker) {
            defaults.set(data, forKey: StatusNotifier.storageKey)
        }
    }

    // MARK: - When a print should be over

    /// The app cannot watch while it is not on screen: the system lets it look only now and then, when it
    /// sees fit. So for every print that is running, a notification is left for the moment the printer
    /// expects to be done. When the app does get to look, what it finds takes that notification's place.
    func scheduleExpected(_ printers: [PrinterViewModel]) {
        for printer in printers {
            let status = printer.status
            // Not heard from (the phone has left the house): what was arranged at the last look stands.
            guard status.reachable, status.hasStatus else { continue }
            let identifier = StatusNotifier.expectedIdentifier(printer.id)
            guard status.activity == .printing else {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                continue
            }
            // Still printing past its own estimate (or it gives none): nothing better to arrange.
            let left = Double(status.timeLeft ?? 0) - Date().timeIntervalSince(status.updatedAt)
            guard left > 0 else { continue }
            let content = UNMutableNotificationContent()
            content.title = printer.config.name
            content.body = "Should be finished about now" + (status.fileName.isEmpty ? "" : ": \(status.fileName)")
            content.sound = .default
            content.threadIdentifier = printer.id.uuidString
            content.userInfo = [StatusNotifier.printerKey: printer.id.uuidString]
            // (A minute's grace, so that the real word can come first when the app happens to be looking.
            // Under the same name as the one left before, which it replaces.)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: left + 60, repeats: false)
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
        }
    }

    private func cancelExpected(_ printers: [UUID]) {
        center.removePendingNotificationRequests(withIdentifiers: printers.map(StatusNotifier.expectedIdentifier))
    }

    private static func expectedIdentifier(_ printer: UUID) -> String {
        "expected-\(printer.uuidString)"
    }

    // MARK: - UNUserNotificationCenterDelegate

    // The variants with a completion handler, on purpose. The system must get its answer on the main
    // thread; the `async` variants give it from a background one, and the app then dies ("Call must be
    // made on main thread") the moment a notification is tapped.

    /// Shown also while the app is on screen.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// A tap opens the printer the notification is about.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let text = response.notification.request.content.userInfo[StatusNotifier.printerKey] as? String
        DispatchQueue.main.async {
            if let id = text.flatMap({ UUID(uuidString: $0) }) {
                self.onOpen?(id)
            }
            completionHandler()
        }
    }
}

/// The looks the system grants the app while it is not on screen ("Background App Refresh"). When they
/// happen is the system's decision: minutes or hours apart, and not at all if the user switched them off.
enum BackgroundRefresh {
    /// Also listed in Info.plist (BGTaskSchedulerPermittedIdentifiers).
    static let identifier = "Layerpeek.refresh"

    /// Asks for the next look. `soon`: a print is running, so there is something to wait for.
    static func schedule(soon: Bool) {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: soon ? 5 * 60 : 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            debugNote("Background refresh requested, not before \(soon ? 5 : 15) min from now")
        } catch {
            // Not on offer (switched off for this app, or the Simulator): changes are then told when the
            // app is next opened, and a running print still has its "should be finished" notification.
            debugNote("Background refresh not scheduled: \(error)")
        }
    }
}

/// Debug builds say on stderr what they do about notifications and looks from the background. For a phone
/// `xcrun devicectl device process launch --console` shows it, for the Simulator `xcrun simctl launch
/// --stderr=`. Release builds say nothing, and do not even put the text together.
func debugNote(_ text: @autoclosure () -> String) {
    #if DEBUG
    let time = Date().formatted(date: .omitted, time: .standard)
    FileHandle.standardError.write(Data("Layerpeek \(time): \(text())\n".utf8))
    #endif
}
