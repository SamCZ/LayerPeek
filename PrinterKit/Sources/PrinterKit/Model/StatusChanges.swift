import Foundation

/// What a printer was doing when it was last heard from. Kept between runs of the app, so that a change is
/// noticed even when the app was not running while it happened.
public struct PrinterSighting: Codable, Equatable, Sendable {
    public var activity: PrinterActivity
    /// The file of the job it was on; empty when it had none.
    public var fileName: String

    public init(activity: PrinterActivity, fileName: String = "") {
        self.activity = activity
        self.fileName = fileName
    }
}

/// A printer has gone from one thing to another.
public struct StatusChange: Equatable, Sendable {
    /// What it was doing before.
    public let from: PrinterSighting
    /// What it is doing now.
    public let to: PrinterActivity

    public init(from: PrinterSighting, to: PrinterActivity) {
        self.from = from
        self.to = to
    }

    /// The change in words, for a notification. `status` is what the printer reports now.
    public func sentence(_ status: PrinterStatus) -> String {
        // A printer that is idle again has forgotten its job: the file is then the one it was on.
        let file = status.fileName.isEmpty ? from.fileName : status.fileName
        let job = file.isEmpty ? "" : ": \(file)"
        let layers = status.totalLayer > 0 ? ", layer \(status.currentLayer) of \(status.totalLayer)" : ""
        switch to {
        case .printing:
            let again = from.activity == .paused && from.fileName == status.fileName
            var text = (again ? "Printing again" : "Started printing") + job
            if let left = status.timeLeft, left > 0 {
                text += ", about \(PrinterStatus.describeDuration(left)) left"
            }
            return text
        case .paused:
            return "Paused" + job + layers
        case .finished:
            return "Print finished" + job + (status.elapsedSeconds > 0 ? ", after \(PrinterStatus.describeDuration(status.elapsedSeconds))" : "")
        case .stopped:
            return "Print stopped" + job + layers
        case .error:
            let reason = PrinterStatus.describePrintError(status.errorNumber)
            return "Print error" + job + (reason.isEmpty ? "" : ". \(reason)")
        case .idle:
            // Some printers go straight back to idle when a job is over, without saying how it ended.
            return from.activity == .printing || from.activity == .paused ? "Print ended" + job : "Idle"
        case .busy:
            return status.headline
        case .offline:
            return "Offline"
        }
    }
}

/// Notices when a printer starts doing something else.
///
/// Only what a printer says counts. One that cannot be reached has not changed, it is merely not heard from
/// (the phone has left the house, the Wi-Fi blinked), and the steps within a print - lowering, exposing,
/// lifting, layer after layer - are no change either.
public struct StatusChangeTracker: Codable, Equatable, Sendable {
    /// What each printer (by the text of its id) was doing when last heard from.
    public private(set) var sightings: [String: PrinterSighting] = [:]

    public init() {}

    /// Takes note of what a printer reports now. Returns the change, when there is one to tell about.
    /// The first report ever is none: there is nothing to compare it with.
    public mutating func observe(_ status: PrinterStatus, printer: UUID) -> StatusChange? {
        guard status.reachable, status.hasStatus else { return nil }
        let now = PrinterSighting(activity: status.activity, fileName: status.hasJob ? status.fileName : "")
        let before = sightings[printer.uuidString]
        guard now != before else { return nil }
        sightings[printer.uuidString] = now
        guard let before else { return nil }
        if now.activity != before.activity {
            return StatusChange(from: before, to: now.activity)
        }
        // The same word for another job: one print ended and the next began (or ended as well) unseen.
        if !now.fileName.isEmpty, !before.fileName.isEmpty {
            return StatusChange(from: before, to: now.activity)
        }
        return nil
    }

    public mutating func forget(_ printer: UUID) {
        sightings[printer.uuidString] = nil
    }
}
