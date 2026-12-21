import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import PrinterKit

// A command-line visit to a real printer with exactly the code the app runs:
//
//   printerprobe status <elegoo|sdcp> <address> [seconds]
//   printerprobe camera <elegoo|sdcp> <address> [--seconds N] [--png file] [--url rtsp://...] [--transport udp|tcp] [--trace]
//
// Read-only on the printer. The camera visit ends its session properly (TEARDOWN) before it returns.

final class CountingSink: VideoFrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var frames: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    func show(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        count += 1
        lock.unlock()
    }
    func clear() {}
}

func line(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

func describe(_ s: PrinterStatus) -> String {
    guard s.reachable else { return "OFFLINE: \(s.error ?? "?")" }
    var parts = ["\(s.headline)"]
    if let step = s.stepDescription { parts.append("step: \(step)") }
    parts.append("\"\(s.name)\" \(s.brand) \(s.model) fw \(s.firmware) [\(s.protocolName)] sn \(s.serial)")
    parts.append("machine \(s.machineStatus) print \(s.printStatus) error \(s.errorNumber)")
    if !s.fileName.isEmpty { parts.append("file \(s.fileName)") }
    if s.totalLayer > 0 { parts.append("layer \(s.currentLayer)/\(s.totalLayer)") }
    parts.append("elapsed \(s.elapsedSeconds)s remaining \(s.remainingSeconds.map(String.init) ?? "-")s")
    if let t = s.resinTemperature { parts.append("resin \(t) -> \(s.resinTargetTemperature ?? 0)") }
    if let t = s.uvLedTemperature { parts.append("uv \(t)") }
    if let t = s.chamberTemperature { parts.append("box \(t)") }
    parts.append("\(s.resolutionX)x\(s.resolutionY) \(s.buildVolume) formats \(s.fileFormats) camera \(s.hasCamera.map(String.init) ?? "?")")
    if let free = s.freeBytes { parts.append("free \(free / 1_048_576) MB") }
    if let connected = s.videoStreamsConnected { parts.append("viewers \(connected)/\(s.videoStreamsAllowed ?? 0)") }
    return parts.joined(separator: " | ")
}

func writePNG(_ image: CGImage, to path: String) -> Bool {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let destination = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 3, let kind: PrinterKind = ["elegoo": .elegooHTTP, "sdcp": .sdcp][arguments[1]] else {
    line("usage: printerprobe status|camera elegoo|sdcp <address> [seconds] [--seconds N] [--png file] [--url rtsp://...] [--transport udp|tcp] [--trace]")
    exit(2)
}
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}
let config = PrinterConfig(name: "probe", host: arguments[2], kind: kind, cameraURL: option("--url") ?? "")
let monitor = PrinterMonitor(config: config)

switch arguments[0] {
case "status":
    let seconds = arguments.count > 3 ? Double(arguments[3]) ?? 8 : 8
    monitor.start { status in line(describe(status)) }
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    monitor.stop()

case "camera":
    let seconds = Double(option("--seconds") ?? "") ?? 8
    monitor.start { _ in }
    var transports: [RTSPTransport] = kind == .sdcp ? [.udp] : [.udp, .tcp]
    switch option("--transport") {
    case "udp": transports = [.udp]
    case "tcp": transports = [.tcp]
    default: break
    }
    let started = Date()
    var trace: (@Sendable (String) -> Void)?
    if arguments.contains("--trace") {
        trace = { text in line(String(format: "[%5.2fs]   ", Date().timeIntervalSince(started)) + text) }
    }
    let stream = CameraStream(urlProvider: { try await monitor.cameraURL() }, transports: transports, journal: RTSPSessionJournal(defaults: nil), trace: trace)
    let sink = CountingSink()
    stream.add(sink: sink)
    stream.onState { state in line(String(format: "[%5.2fs] state: ", Date().timeIntervalSince(started)) + "\(state)") }
    stream.onStats { stats in
        line(String(format: "[%5.2fs] %dx%d %.1f fps %.0f kbit/s, %d packets lost, %d pictures dropped, via %@ (%@)", Date().timeIntervalSince(started), stats.width, stats.height,
                    stats.framesPerSecond, stats.kilobitsPerSecond, stats.lostPackets, stats.droppedFrames, stats.transport + (stats.hardwareDecoding ? ", video chip" : ", software decoder"), stats.server))
    }
    stream.start()
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    line("frames shown: \(sink.frames)")
    if let path = option("--png") {
        if let image = stream.snapshot() {
            line(writePNG(image, to: path) ? "wrote \(path) (\(image.width)x\(image.height))" : "could not write \(path)")
        } else {
            line("no picture to write")
        }
    }
    let stopping = Date()
    await stream.stop()
    line(String(format: "stopped (session ended on the printer) in %.2fs", Date().timeIntervalSince(stopping)))
    monitor.stop()

default:
    line("unknown command \(arguments[0])")
    exit(2)
}
