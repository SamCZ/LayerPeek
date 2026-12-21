import Foundation

/// The HTTP interface of ELEGOO resin printers whose firmware reports "APIProtocol 0.0.1" (Jupiter 2):
/// plain HTTP on port 8080, JSON answers.
///
/// This client is read-only and sends exactly two requests, `GET /info` and `GET /status`, neither of which
/// needs a session. That is deliberate:
///
///  - The printer's service does not survive malformed requests (it restarts and forgets every session), so
///    nothing but request shapes that are known to work may be sent.
///  - `GET /login` binds the printer to ONE client address ("IP already bound by ..." for everybody else).
///    Logging in from the phone would lock out the slicer on the computer, so this app never logs in.
///  - The camera needs no session either: it is an RTSP server of its own at rtsp://<address>:8554/camera,
///    the address `/api/printer/livecamera` would hand out.
public struct ElegooClient: Sendable {
    public static let defaultPort = 8080

    public let host: String
    public let port: Int

    public init(host: String) {
        let parts = PrinterConfig.splitHost(host)
        self.host = parts.host
        self.port = parts.port ?? ElegooClient.defaultPort
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    private enum Path: String {
        case info = "/info"
        case status = "/status"
    }

    private func get(_ path: Path) async throws -> JSONObject {
        guard !host.isEmpty, let url = URL(string: "http://\(host):\(port)\(path.rawValue)") else {
            throw PrinterError("\"\(host)\" is not an address")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await ElegooClient.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PrinterError("no HTTP answer") }
        guard http.statusCode == 200 else { throw PrinterError("HTTP \(http.statusCode)") }
        guard let object = JSONObject(data: data) else { throw PrinterError("the answer is not JSON") }
        return object
    }

    /// Who the printer is (`GET /info`), written into `status`.
    public func loadIdentity(into status: inout PrinterStatus) async throws {
        let info = try await get(.info)
        try ElegooClient.apply(info: info, to: &status, host: host)
    }

    /// What the printer is doing (`GET /status`), written into `status`.
    public func loadStatus(into status: inout PrinterStatus) async throws {
        let answer = try await get(.status)
        ElegooClient.apply(status: answer, to: &status)
    }

    // MARK: - Reading the answers (pure, tested without a printer)

    static func apply(info: JSONObject, to status: inout PrinterStatus, host: String) throws {
        guard info.has("model"), info.has("APIProtocol") else {
            throw PrinterError("The device at \(host) answers, but not like an ELEGOO printer with a network interface")
        }
        status.name = info.string("name")
        status.brand = info.string("brand")
        status.model = info.string("model")
        status.serial = info.string("sn")
        status.firmware = info.string("firmware")
        status.protocolName = "ELEGOO API \(info.string("APIProtocol"))"
        status.address = info.string("ip").isEmpty ? host : info.string("ip")
        status.resolutionX = info.int("resolutionX")
        status.resolutionY = info.int("resolutionY")
        status.fileFormats = info.strings("file_support")
        status.capabilities = info.strings("capabilities")
        if info.has("camera") {
            status.hasCamera = info.flag("camera")
        }
    }

    static func apply(status answer: JSONObject, to status: inout PrinterStatus) {
        guard let s = answer.object("status") else {
            status.hasStatus = false
            return
        }
        status.hasStatus = true
        status.machineStatus = s.int("CurrentStatus")
        status.resinTemperature = s.number("TempOfResin")
        status.resinTargetTemperature = s.number("TempOfResinTarget")
        status.uvLedTemperature = s.number("TempOfUVLED")
        if let print = s.object("PrintInfo") {
            status.printStatus = print.int("Status")
            status.errorNumber = print.int("ErrorNumber")
            status.fileName = print.string("Filename")
            status.currentLayer = max(print.int("CurrentLayer"), 0)
            status.totalLayer = max(print.int("TotalLayer"), 0)
            // This interface counts in seconds (SDCP counts in milliseconds).
            status.elapsedSeconds = max(print.int("CurrentTicks"), 0)
            status.remainingSeconds = print.has("LeftTicks") ? max(print.int("LeftTicks"), 0) : nil
        } else {
            status.printStatus = 0
            status.errorNumber = 0
            status.fileName = ""
            status.currentLayer = 0
            status.totalLayer = 0
            status.elapsedSeconds = 0
            status.remainingSeconds = nil
        }
    }
}
