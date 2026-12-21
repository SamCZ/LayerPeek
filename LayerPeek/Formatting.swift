import PrinterKit
import SwiftUI

enum Format {
    /// "3 h 05 min", "12 min", "45 s".
    static func duration(_ seconds: Int) -> String {
        PrinterStatus.describeDuration(seconds)
    }

    static func temperature(_ degrees: Double) -> String {
        let rounded = (degrees * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded)) °C" : String(format: "%.1f °C", rounded)
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded(.down))) %"
    }

    static func megabytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    /// When the job will be done, as a time of day ("14:35", or "Mon 09:10" when that is not today).
    static func finishTime(secondsLeft: Int, from now: Date = Date()) -> String {
        let end = now.addingTimeInterval(TimeInterval(secondsLeft))
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(Calendar.current.isDate(end, inSameDayAs: now) ? "jm" : "EEE jm")
        return formatter.string(from: end)
    }
}

extension PrintCommand {
    /// The word on its button.
    var title: String {
        switch self {
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .stop: return "Stop"
        }
    }

    var symbol: String {
        switch self {
        case .pause: return "pause.fill"
        case .resume: return "play.fill"
        case .stop: return "stop.fill"
        }
    }

    /// On the button while the printer is being asked.
    var progressTitle: String {
        switch self {
        case .pause: return "Pausing"
        case .resume: return "Resuming"
        case .stop: return "Stopping"
        }
    }

    /// The question put before anything is sent.
    func question(printer name: String) -> String {
        switch self {
        case .pause: return "Pause the print on \(name)?"
        case .resume: return "Resume the print on \(name)?"
        case .stop: return "Stop the print on \(name)?"
        }
    }

    /// The button that says yes to that question.
    var confirmation: String {
        switch self {
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .stop: return "Stop the print"
        }
    }

    /// What saying yes means, for the job `status` describes.
    func consequence(_ status: PrinterStatus) -> String {
        switch self {
        case .pause:
            return "The print waits until it is resumed."
        case .resume:
            return "The printer starts moving again. Make sure nobody is working on it."
        case .stop:
            var text = status.fileName.isEmpty ? "The print" : "\(status.fileName)"
            text += status.totalLayer > 0 ? " ends at layer \(status.currentLayer) of \(status.totalLayer)." : " ends here."
            return text + " A stopped print cannot be resumed."
        }
    }

    /// The heading when the printer did not do it.
    var failureTitle: String {
        switch self {
        case .pause: return "The print was not paused"
        case .resume: return "The print was not resumed"
        case .stop: return "The print was not stopped"
        }
    }
}

extension PrinterActivity {
    var color: Color {
        switch self {
        case .offline: return .gray
        case .idle: return .secondary
        case .printing: return .blue
        case .paused, .stopped: return .orange
        case .finished: return .green
        case .busy: return .teal
        case .error: return .red
        }
    }

    var symbol: String {
        switch self {
        case .offline: return "wifi.slash"
        case .idle: return "moon.zzz"
        case .printing: return "square.stack.3d.up"
        case .paused: return "pause.circle"
        case .stopped: return "stop.circle"
        case .finished: return "checkmark.circle"
        case .busy: return "hourglass"
        case .error: return "exclamationmark.triangle"
        }
    }
}
