import PrinterKit
import SwiftUI

/// Everything about one printer: camera, job, temperatures, the machine and its camera connection.
struct PrinterDetailView: View {
    let printer: PrinterViewModel

    @State private var showsFullScreen: Bool
    @State private var editing: Bool

    /// `opening`: "fullscreen" or "editor" to come up with that already open (see `DashboardView`).
    init(printer: PrinterViewModel, opening: String? = nil) {
        self.printer = printer
        _showsFullScreen = State(initialValue: opening == "fullscreen")
        _editing = State(initialValue: opening == "editor")
    }

    var body: some View {
        let status = printer.status
        List {
            Section {
                CameraPane(printer: printer)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay(alignment: .bottomTrailing) {
                        if printer.cameraState.isLive {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(.black.opacity(0.45), in: Circle())
                                .padding(10)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if printer.config.cameraEnabled { showsFullScreen = true }
                    }
                    .listRowInsets(EdgeInsets())
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Shows the camera on the whole screen")
            }

            Section("State") {
                HStack {
                    Text("Printer")
                    Spacer()
                    StatusBadge(status: status)
                }
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                if let problem = status.error {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // Right under the state they act on, where they are seen without scrolling.
                if !printer.commands.isEmpty {
                    PrintControls(printer: printer)
                        .padding(.vertical, 4)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                } else if !printer.config.kind.printControl, !status.possibleCommands.isEmpty {
                    Text("This printer cannot be paused or stopped from here: it takes such requests only from the one computer that is logged in to it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if status.hasJob {
                    if !status.fileName.isEmpty {
                        LabeledContent("File", value: status.fileName)
                    }
                    if let progress = status.progress {
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent("Progress", value: Format.percent(progress))
                            ProgressView(value: progress)
                                .tint(status.activity.color)
                        }
                    }
                    if status.activity == .printing, let step = status.stepDescription {
                        LabeledContent("Now", value: step)
                    }
                    if status.totalLayer > 0 {
                        LabeledContent("Layer", value: "\(status.currentLayer) of \(status.totalLayer)")
                    }
                    if status.elapsedSeconds > 0 {
                        LabeledContent("Time so far", value: Format.duration(status.elapsedSeconds))
                    }
                    if let left = status.timeLeft, left > 0 {
                        LabeledContent("Time left", value: Format.duration(left))
                        LabeledContent("Done at about", value: Format.finishTime(secondsLeft: left))
                    }
                    if status.errorNumber != 0 {
                        Label(PrinterStatus.describePrintError(status.errorNumber), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }

            let readings = TemperatureRow.readings(status)
            if !readings.isEmpty {
                Section("Temperatures") {
                    ForEach(readings, id: \.name) { reading in
                        LabeledContent(reading.name, value: reading.value)
                    }
                }
            }

            if printer.config.cameraEnabled {
                Section("Camera") {
                    LabeledContent("Stream", value: cameraSummary)
                    if printer.cameraState.isLive {
                        let stats = printer.cameraStats
                        if stats.width > 0 {
                            LabeledContent("Picture", value: "\(stats.width) × \(stats.height), \(Int(stats.framesPerSecond.rounded())) per second")
                            LabeledContent("Data", value: String(format: "%.1f Mbit/s over %@", stats.kilobitsPerSecond / 1000, stats.transport))
                            if stats.lostPackets > 0 || stats.droppedFrames > 0 {
                                LabeledContent("Lost on the way", value: "\(stats.lostPackets) packets, \(stats.droppedFrames) pictures")
                            }
                        }
                    }
                    if let connected = status.videoStreamsConnected, let allowed = status.videoStreamsAllowed, allowed > 0 {
                        LabeledContent("Viewers the printer counts", value: "\(connected) of \(allowed)")
                    }
                    Button("Reconnect camera") {
                        printer.reconnectCamera()
                    }
                }
            }

            Section("Printer") {
                if !status.model.isEmpty {
                    // ("ELEGOO Jupiter 2" already names its maker; "GK3Pro" does not.)
                    LabeledContent("Model", value: status.brand.isEmpty || status.model.contains(status.brand) ? status.model : "\(status.brand) \(status.model)")
                }
                LabeledContent("Address", value: printer.config.host)
                LabeledContent("Speaks", value: status.protocolName.isEmpty ? printer.config.kind.title : status.protocolName)
                if !status.firmware.isEmpty {
                    LabeledContent("Firmware", value: status.firmware)
                }
                if !status.serial.isEmpty {
                    LabeledContent("Serial number", value: status.serial)
                }
                if status.resolutionX > 0 {
                    LabeledContent("Screen", value: "\(status.resolutionX) × \(status.resolutionY) pixels")
                }
                if !status.buildVolume.isEmpty {
                    LabeledContent("Build volume", value: "\(status.buildVolume.replacingOccurrences(of: "x", with: " × ")) mm")
                }
                if !status.fileFormats.isEmpty {
                    LabeledContent("Prints", value: status.fileFormats.joined(separator: ", "))
                }
                if let free = status.freeBytes {
                    LabeledContent("Free storage", value: Format.megabytes(free))
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .modifier(MiddleColumn())
        #endif
        .navigationTitle(printer.config.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { editing = true }
            }
        }
        .sheet(isPresented: $editing) {
            PrinterEditorView(printer: printer)
        }
        .fullScreenCover(isPresented: $showsFullScreen) {
            CameraFullScreenView(printer: printer)
        }
        .alert(printer.commandFailure?.command.failureTitle ?? "", isPresented: hasFailure, presenting: printer.commandFailure) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            Text(failure.reason)
        }
    }

    private var hasFailure: Binding<Bool> {
        Binding(get: { printer.commandFailure != nil }, set: { if !$0 { printer.commandFailure = nil } })
    }

    private var cameraSummary: String {
        switch printer.cameraState {
        case .off: return "Stopped"
        case .connecting(let what): return what
        case .live: return "Live"
        case .failed: return "No picture"
        }
    }
}

#if targetEnvironment(macCatalyst)
/// A Mac window can be far wider than the camera picture and the lines under it want to be: they keep to a
/// column in its middle, so that the state and its buttons stay in sight under the picture. (Done with the
/// margins of what scrolls, so that scrolling still works anywhere in the window.)
private struct MiddleColumn: ViewModifier {
    var width: CGFloat = 700

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let margin = (geometry.size.width - width) / 2
            content.contentMargins(.horizontal, margin > 20 ? margin : nil, for: .scrollContent)
        }
    }
}
#endif
