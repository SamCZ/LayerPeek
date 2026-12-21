import Foundation

/// Which local-network interface a printer speaks.
public enum PrinterKind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// ELEGOO resin printers whose firmware reports "APIProtocol 0.0.1" (Jupiter 2): plain HTTP on port 8080.
    case elegooHTTP = "elegoo-http"
    /// SDCP V3.0.0, printers on CBD / ChiTu mainboards (UniFormation GK3 / GK3 Pro, ELEGOO Saturn 4 Ultra ...):
    /// discovery on UDP 3000, control over ws://<address>:3030/websocket.
    case sdcp = "sdcp-v3"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .elegooHTTP: return "ELEGOO HTTP"
        case .sdcp: return "SDCP V3"
        }
    }

    public var detail: String {
        switch self {
        case .elegooHTTP: return "ELEGOO Jupiter 2 (port 8080)"
        case .sdcp: return "UniFormation GK3 / GK3 Pro and other ChiTu mainboards"
        }
    }

    /// The camera address these printers use when the printer is not asked for it (or does not say).
    public func defaultCameraURL(host: String) -> URL? {
        let bare = PrinterConfig.splitHost(host).host
        switch self {
        case .elegooHTTP: return URL(string: "rtsp://\(bare):8554/camera")
        case .sdcp: return URL(string: "rtsp://\(bare):554/video")
        }
    }

    /// Whether the app can pause, resume and stop a print over this interface.
    ///
    /// SDCP has plain commands for it. The ELEGOO interface has requests for it as well, but takes them only
    /// inside a session, and it gives its session to one address alone (see `ElegooClient`): while the
    /// computer with the slicer holds it, nobody else gets one.
    public var printControl: Bool {
        switch self {
        case .elegooHTTP: return false
        case .sdcp: return true
        }
    }
}

/// What can be asked of a printer about the job it is on.
public enum PrintCommand: String, CaseIterable, Sendable {
    case pause, resume, stop
}

/// A printer the user set up: where it is and what it speaks.
public struct PrinterConfig: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Address or host name, optionally with ":port" for the control interface.
    public var host: String
    public var kind: PrinterKind
    /// An RTSP address to use instead of the printer's own. Empty: ask the printer / use its usual one.
    public var cameraURL: String
    /// Whether the camera is shown (and so a stream held open) for this printer.
    public var cameraEnabled: Bool

    public init(id: UUID = UUID(), name: String, host: String, kind: PrinterKind, cameraURL: String = "", cameraEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.host = host
        self.kind = kind
        self.cameraURL = cameraURL
        self.cameraEnabled = cameraEnabled
    }

    /// What the app offers to ask of this printer's job right now: nothing over an interface it cannot ask
    /// through, and nothing of a printer that lists what it can do without print control among it.
    public func commands(for status: PrinterStatus) -> [PrintCommand] {
        guard kind.printControl else { return [] }
        if !status.capabilities.isEmpty, !status.capabilities.contains("PRINT_CONTROL") { return [] }
        return status.possibleCommands
    }

    /// "192.168.1.5:8080" -> ("192.168.1.5", 8080); a bare address -> (address, nil).
    public static func splitHost(_ text: String) -> (host: String, port: Int?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // (An IPv6 literal has several colons; those are taken whole.)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port) {
            return (String(parts[0]), port)
        }
        return (trimmed, nil)
    }
}

/// What a printer is doing, reduced to what a status badge needs.
public enum PrinterActivity: String, Codable, Sendable {
    case offline, idle, printing, paused, finished, stopped, busy, error
}

/// What a printer says about itself and what it is doing.
/// ELEGOO: `GET /info` and `GET /status`. SDCP: the attributes and status messages.
public struct PrinterStatus: Equatable, Sendable {
    public var reachable = false
    /// Why not, when `!reachable`.
    public var error: String?

    // --- Who it is
    public var name = ""
    public var brand = ""
    public var model = ""
    public var serial = ""
    public var firmware = ""
    public var protocolName = ""
    public var address = ""
    public var resolutionX = 0
    public var resolutionY = 0
    public var buildVolume = ""
    public var fileFormats: [String] = []
    public var capabilities: [String] = []
    public var hasCamera: Bool?
    public var freeBytes: UInt64?
    /// SDCP: how many camera viewers the printer counts, and how many it says it allows.
    public var videoStreamsConnected: Int?
    public var videoStreamsAllowed: Int?

    // --- What it is doing
    public var hasStatus = false
    public var machineStatus = 0
    public var printStatus = 0
    public var errorNumber = 0
    public var fileName = ""
    public var currentLayer = 0
    public var totalLayer = 0
    public var elapsedSeconds = 0
    /// The printer's own estimate; nil when it gives none.
    public var remainingSeconds: Int?
    public var resinTemperature: Double?
    public var resinTargetTemperature: Double?
    public var uvLedTemperature: Double?
    public var chamberTemperature: Double?
    public var chamberTargetTemperature: Double?

    public var updatedAt = Date()

    public init() {}

    public var isPrinting: Bool { hasStatus && machineStatus == 1 }

    public var activity: PrinterActivity {
        guard reachable else { return .offline }
        guard hasStatus else { return .busy }
        switch machineStatus {
        case 0:
            // An idle machine still remembers how its last job ended.
            if !fileName.isEmpty || totalLayer > 0 {
                if printStatus == 9 { return .finished }
                if printStatus == 7 || printStatus == 8 { return .stopped }
            }
            return .idle
        case 1:
            if errorNumber != 0 { return .error }
            switch printStatus {
            case 5, 6: return .paused
            case 7, 8: return .stopped
            case 9: return .finished
            default: return .printing
            }
        default:
            return .busy
        }
    }

    /// One or two words for the badge.
    public var headline: String {
        switch activity {
        case .offline: return "Offline"
        case .idle: return "Idle"
        case .printing: return "Printing"
        case .paused: return printStatus == 5 ? "Pausing" : "Paused"
        case .finished: return "Finished"
        case .stopped: return printStatus == 7 ? "Stopping" : "Stopped"
        case .error: return "Error"
        case .busy: return hasStatus ? PrinterStatus.describeMachineStatus(machineStatus) : "Connected"
        }
    }

    /// What the print is doing right now ("Exposing", "Warming the resin" ...), when it is worth saying.
    public var stepDescription: String? {
        guard hasStatus, machineStatus == 1 else { return nil }
        return PrinterStatus.describePrintStatus(printStatus)
    }

    /// Layers done out of all layers, 0...1. Nil when there is no job to speak of.
    public var progress: Double? {
        guard hasStatus, totalLayer > 0 else { return nil }
        switch activity {
        case .printing, .paused, .finished, .stopped, .error:
            return min(max(Double(currentLayer) / Double(totalLayer), 0), 1)
        default:
            return nil
        }
    }

    /// The time left, when it means something: while a job is under way. (A printer that has finished
    /// still reports what was left of its own estimate.)
    public var timeLeft: Int? {
        switch activity {
        case .printing, .paused: return remainingSeconds
        default: return nil
        }
    }

    /// Whether there is a job (running or just ended) whose file, layers and times are worth showing.
    public var hasJob: Bool {
        switch activity {
        case .printing, .paused, .finished, .stopped, .error: return true
        default: return false
        }
    }

    /// What can be asked of the job right now, going by what the printer reports. (Whether this app can ask
    /// the printer at all is `PrinterConfig.commands(for:)`.)
    public var possibleCommands: [PrintCommand] {
        guard reachable, hasStatus, machineStatus == 1 else { return [] }
        switch printStatus {
        case 7, 8, 9: return []         // stopping, stopped, finished: nothing is left to ask
        case 5: return [.stop]          // pausing: on its way to "paused"
        case 6: return [.resume, .stop]
        default: return errorNumber != 0 ? [.stop] : [.pause, .stop]
        }
    }

    /// Whether the report shows what `command` asks for as done or under way. (A printer's answer to a
    /// request can go missing; what it reports about the job is what counts.)
    public func shows(_ command: PrintCommand) -> Bool {
        guard reachable, hasStatus else { return false }
        switch command {
        case .pause: return activity == .paused
        case .resume: return activity == .printing
        case .stop: return activity == .stopped || activity == .idle
        }
    }

    public static func describeMachineStatus(_ status: Int) -> String {
        switch status {
        case 0: return "Idle"
        case 1: return "Printing"
        case 2: return "Receiving a file"
        case 3: return "Exposure test"
        case 4: return "Self-check"
        default: return "Busy"
        }
    }

    public static func describePrintStatus(_ status: Int) -> String {
        switch status {
        case 0: return "Idle"
        case 1: return "Homing"
        case 2: return "Lowering"
        case 3: return "Exposing"
        case 4: return "Lifting"
        case 5: return "Pausing"
        case 6: return "Paused"
        case 7: return "Stopping"
        case 8: return "Stopped"
        case 9: return "Finished"
        case 10: return "Checking the file"
        // Seen on a Jupiter 2 between "checking the file" and the first layer.
        case 13, 15, 16, 17: return "Preparing"
        case 18: return "Warming the resin"
        default: return "Working"
        }
    }

    /// "3 h 05 min", "12 min", "45 s".
    public static func describeDuration(_ seconds: Int) -> String {
        let seconds = max(seconds, 0)
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 {
            return String(format: "%d h %02d min", hours, minutes)
        }
        if minutes > 0 {
            return "\(minutes) min"
        }
        return "\(seconds) s"
    }

    public static func describePrintError(_ number: Int) -> String {
        switch number {
        case 0: return ""
        case 1: return "The file's checksum does not match"
        case 2: return "The file could not be read"
        case 3: return "The file is for another screen resolution"
        case 4: return "The file format is not recognised"
        case 5: return "The file is for another machine model"
        default: return "The printer reports error \(number)"
        }
    }
}

/// An error with a sentence a person can read.
public struct PrinterError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension Error {
    /// The sentence to show for this error.
    var readable: String {
        if let error = self as? PrinterError { return error.message }
        return (self as NSError).localizedDescription
    }
}
