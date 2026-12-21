import PrinterKit
import SwiftUI

/// "Printing", "Idle", "Offline" ... in the colour of the state.
struct StatusBadge: View {
    let status: PrinterStatus

    var body: some View {
        let activity = status.activity
        Label(status.headline, systemImage: activity.symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(activity.color)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(activity.color.opacity(0.14), in: Capsule())
            .accessibilityLabel("State: \(status.headline)")
    }
}

/// The camera picture of a printer, or what stands in for it while there is none.
struct CameraPane: View {
    let printer: PrinterViewModel
    var fills = false

    var body: some View {
        ZStack {
            Color.black
            if printer.config.cameraEnabled {
                VideoDisplayView(stream: printer.camera, fills: fills)
                    .opacity(printer.cameraState.isLive ? 1 : 0)
                if !printer.cameraState.isLive {
                    CameraStateLabel(state: printer.cameraState)
                        .padding(16)
                }
            } else {
                Label("Camera switched off", systemImage: "video.slash")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(printer.cameraState.isLive ? "Live camera picture of \(printer.config.name)" : "Camera of \(printer.config.name)")
    }
}

/// Says what the camera is waiting for, or why there is no picture.
struct CameraStateLabel: View {
    let state: CameraState

    var body: some View {
        VStack(spacing: 8) {
            switch state {
            case .off:
                Image(systemName: "video.slash")
                Text("Camera stopped")
            case .connecting(let what):
                ProgressView()
                    .tint(.white)
                Text(what)
            case .failed(let why):
                Image(systemName: "exclamationmark.triangle")
                Text(why)
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .minimumScaleFactor(0.8)
                Text("Trying again")
                    .foregroundStyle(.white.opacity(0.55))
            case .live:
                EmptyView()
            }
        }
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.85))
    }
}

/// File, progress, layers and times of the job a printer is on (or has just ended).
struct JobSummary: View {
    let status: PrinterStatus

    var body: some View {
        if status.hasJob {
            VStack(alignment: .leading, spacing: 6) {
                if !status.fileName.isEmpty {
                    Text(status.fileName)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let progress = status.progress {
                    HStack(spacing: 10) {
                        ProgressView(value: progress)
                            .tint(status.activity.color)
                        Text(Format.percent(progress))
                            .font(.subheadline.monospacedDigit().weight(.medium))
                    }
                }
                Text(details)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if status.errorNumber != 0 {
                    Label(PrinterStatus.describePrintError(status.errorNumber), systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var details: String {
        var parts: [String] = []
        if status.activity == .printing, let step = status.stepDescription, step != "Printing" {
            parts.append(step)
        }
        if status.totalLayer > 0 {
            parts.append("Layer \(status.currentLayer) of \(status.totalLayer)")
        }
        if status.elapsedSeconds > 0 {
            parts.append("\(Format.duration(status.elapsedSeconds)) so far")
        }
        if let left = status.timeLeft, left > 0 {
            parts.append("\(Format.duration(left)) left")
        }
        return parts.joined(separator: " · ")
    }
}

/// The buttons that pause, resume or stop the job a printer is on. A press only brings up a question:
/// nothing is sent to the printer before the user has said yes to it.
struct PrintControls: View {
    let printer: PrinterViewModel
    /// The button that was pressed and is waiting for a yes or no.
    @State private var asking: PrintCommand?

    var body: some View {
        // The request the printer is being asked right now, if any.
        let inFlight = printer.commandInFlight
        HStack(spacing: 12) {
            ForEach(printer.commands, id: \.self) { command in
                Button {
                    asking = command
                } label: {
                    Group {
                        if inFlight == command {
                            HStack(spacing: 8) {
                                // (Small: at the buttons' own size the wheel makes the row taller.)
                                ProgressView().controlSize(.small)
                                Text(command.progressTitle)
                            }
                        } else {
                            // (Not a Label: in a list row its picture takes the app's colour, not the button's.)
                            HStack(spacing: 8) {
                                Image(systemName: command.symbol)
                                    .accessibilityHidden(true)
                                Text(command.title)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(command == .stop ? .red : .accentColor)
                .accessibilityHint("Asks before anything is sent to the printer")
                // On the button itself, so that the question points at what was pressed.
                .confirmationDialog(command.question(printer: printer.config.name), isPresented: isAsking(command), titleVisibility: .visible) {
                    Button(command.confirmation, role: command == .stop ? .destructive : nil) {
                        printer.perform(command)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(command.consequence(printer.status))
                }
            }
        }
        .controlSize(.large)
        .disabled(inFlight != nil)
    }

    private func isAsking(_ command: PrintCommand) -> Binding<Bool> {
        Binding(get: { asking == command }, set: { if !$0, asking == command { asking = nil } })
    }
}

/// The temperatures a printer reports, side by side. Nothing when it reports none.
struct TemperatureRow: View {
    let status: PrinterStatus

    var body: some View {
        let readings = TemperatureRow.readings(status)
        if !readings.isEmpty {
            HStack(spacing: 14) {
                ForEach(readings, id: \.name) { reading in
                    Label {
                        Text("\(reading.name) \(reading.value)")
                    } icon: {
                        Image(systemName: reading.symbol)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    struct Reading {
        let name: String
        let value: String
        let symbol: String
    }

    static func readings(_ status: PrinterStatus) -> [Reading] {
        guard status.hasStatus else { return [] }
        var out: [Reading] = []
        if let resin = status.resinTemperature {
            var value = Format.temperature(resin)
            if let target = status.resinTargetTemperature, target > 0 {
                value += " → \(Format.temperature(target))"
            }
            out.append(Reading(name: "Resin", value: value, symbol: "drop"))
        }
        if let chamber = status.chamberTemperature {
            var value = Format.temperature(chamber)
            if let target = status.chamberTargetTemperature, target > 0 {
                value += " → \(Format.temperature(target))"
            }
            out.append(Reading(name: "Chamber", value: value, symbol: "thermometer.medium"))
        }
        if let led = status.uvLedTemperature {
            out.append(Reading(name: "UV LED", value: Format.temperature(led), symbol: "lightbulb.led"))
        }
        return out
    }
}

/// One printer on the overview: camera on top, state below.
struct PrinterCard: View {
    let printer: PrinterViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CameraPane(printer: printer)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(printer.config.name)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    StatusBadge(status: printer.status)
                }
                JobSummary(status: printer.status)
                TemperatureRow(status: printer.status)
                if let problem = printer.status.error {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .padding(14)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
