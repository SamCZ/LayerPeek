import Foundation

// SDCP V3.0.0 ("Smart Device Control Protocol"): the local-network interface of resin printers built on
// mainboards by CBD / ChiTu Systems - UniFormation GK3 / GK3 Pro, ELEGOO Saturn 4 Ultra and others.
// The protocol is published (github.com/cbd-tech/SDCP-Smart-Device-Control-Protocol-V3.0.0).
//
//   discovery   the text "M99999" as a UDP datagram to port 3000; the printer answers with a JSON
//               description of itself
//   control     ws://<address>:3030/websocket. Requests are JSON text messages
//                   {"Id": <Id of the discovery answer>, "Data": {"Cmd": n, "Data": {...}, "RequestID": <32 hex>,
//                    "MainboardID": <id>, "TimeStamp": <ms>, "From": 1}}
//               and the printer answers with {"Topic": "sdcp/response/<id>", "Data": {"Cmd": n, "Data":
//               {"Ack": 0, ...}, "RequestID": ...}}. It also sends "sdcp/status/<id>" and
//               "sdcp/attributes/<id>" messages when asked (Cmd 0, Cmd 1) and whenever something changes.
//   camera      Cmd 386 {"Enable": 1} answers with the address of an RTSP stream.
//   print       Cmd 129 pauses the running print, Cmd 131 continues it, Cmd 130 stops it. Each takes {} and is
//               answered with {"Ack": 0} when the printer agrees (the publication names no other answers).
//
// This file is the messages only (pure functions, tested without a printer).

/// What a printer says about itself when it is asked who is there.
public struct SDCPDevice: Equatable, Sendable {
    /// "Machine brand identifier"; sent back with every request.
    public var id = ""
    public var name = ""
    public var machineName = ""
    public var brandName = ""
    public var address = ""
    public var mainboardID = ""
    public var protocolVersion = ""
    public var firmwareVersion = ""

    public var isV3: Bool { protocolVersion.hasPrefix("V3") }
}

/// The commands used here (Cmd). The first two only read; the camera switch and the three for a running
/// print change something on the printer.
public enum SDCPCommand {
    public static let status = 0          // report the status again
    public static let attributes = 1      // report the attributes again
    public static let pausePrint = 129    // {} - answered with {"Ack": 0} when the printer agrees
    public static let stopPrint = 130     // {}
    public static let continuePrint = 131 // {}
    public static let videoStream = 386   // {"Enable": 1}

    /// The command that asks for `command`.
    public static func print(_ command: PrintCommand) -> Int {
        switch command {
        case .pause: return pausePrint
        case .resume: return continuePrint
        case .stop: return stopPrint
        }
    }
}

public struct SDCPPrintInfo: Equatable, Sendable {
    public var status = 0
    public var currentLayer = 0
    public var totalLayer = 0
    public var currentTicksMs = 0 // time printed so far
    public var totalTicksMs = 0   // the printer's estimate for the whole job
    public var filename = ""
    public var errorNumber = 0
    public var taskID = ""
}

public struct SDCPStatus: Equatable, Sendable {
    /// What the machine is doing; usually one entry.
    public var currentStatus: [Int] = []
    public var previousStatus = 0
    public var tempOfUVLED: Double?
    public var tempOfBox: Double?
    public var tempTargetBox: Double?
    public var print = SDCPPrintInfo()

    /// The entry that says most: anything but "idle" when there is one.
    public var machineStatus: Int {
        var status = 0
        for entry in currentStatus where entry != 0 {
            status = entry
        }
        return status
    }
}

public struct SDCPAttributes: Equatable, Sendable {
    public var name = ""
    public var machineName = ""
    public var brandName = ""
    public var protocolVersion = ""
    public var firmwareVersion = ""
    public var address = ""
    public var mainboardID = ""
    public var resolutionX = 0 // from "Resolution": "15120x6230"
    public var resolutionY = 0
    public var buildSize = ""  // "XYZsize" as sent
    public var capabilities: [String] = []
    public var supportFileType: [String] = []
    public var cameraStatus = 0 // 1 = a camera is connected
    public var numberOfVideoStreamConnected = 0
    public var maximumVideoStreamAllowed = 0
    public var usbDiskStatus = 0
    public var remainingMemory: UInt64 = 0
    public var videoURL = ""    // (this firmware never sets it)
}

/// The answer to a request.
public struct SDCPAnswer: Equatable, Sendable {
    public var cmd = -1
    public var ack = -1 // 0 = done
    public var requestID = ""
    /// The answer's inner "Data" object, as text.
    public var dataJSON = "{}"

    /// Cmd 386: the address of the camera stream, empty when the printer gave none.
    public var videoURL: String {
        JSONObject(text: dataJSON)?.string("VideoUrl") ?? ""
    }
}

public enum SDCPIncoming: Equatable, Sendable {
    case status(SDCPStatus)
    case attributes(SDCPAttributes)
    case response(SDCPAnswer)
    /// 1 = the MD5 of a transferred file did not match, 2 = wrong format.
    case error(Int)
    case notice
}

public enum SDCPMessages {
    public static let discoveryRequest = "M99999"

    public static func parseDiscovery(_ data: Data) -> SDCPDevice? {
        guard let root = JSONObject(data: data), let info = root.object("Data") else { return nil }
        var device = SDCPDevice()
        device.id = root.string("Id")
        device.name = info.string("Name")
        device.machineName = info.string("MachineName")
        device.brandName = info.string("BrandName")
        device.address = info.string("MainboardIP")
        device.mainboardID = info.string("MainboardID")
        device.protocolVersion = info.string("ProtocolVersion")
        device.firmwareVersion = info.string("FirmwareVersion")
        return device.mainboardID.isEmpty ? nil : device
    }

    /// 32 hex characters: request ids.
    public static func makeID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// `dataJSON` is the request's inner "Data" object ("{}" when the command takes none).
    /// The members are written in the order ChituManager writes them.
    public static func makeRequest(device: SDCPDevice, cmd: Int, dataJSON: String = "{}", requestID: String, timeStampMs: Int64) -> String {
        let data = JSONObject(text: dataJSON) != nil ? dataJSON : "{}"
        return "{\"Id\":\(jsonQuoted(device.id)),\"Data\":{\"Cmd\":\(cmd),\"Data\":\(data),\"RequestID\":\(jsonQuoted(requestID)),"
            + "\"MainboardID\":\(jsonQuoted(device.mainboardID)),\"TimeStamp\":\(timeStampMs),\"From\":1}}"
    }

    public static func parseMessage(_ text: String) -> SDCPIncoming? {
        guard let root = JSONObject(text: text) else { return nil }
        let topic = root.string("Topic")
        let status = root.object("Status")
        let attributes = root.object("Attributes")
        let data = root.object("Data")

        if topic.contains("sdcp/status") || (topic.isEmpty && status != nil) {
            guard let status else { return nil }
            return .status(parseStatus(status))
        }
        if topic.contains("sdcp/attributes") || (topic.isEmpty && attributes != nil) {
            guard let attributes else { return nil }
            return .attributes(parseAttributes(attributes))
        }
        if topic.contains("sdcp/response") || (topic.isEmpty && data?.has("Cmd") == true) {
            guard let data else { return nil }
            var answer = SDCPAnswer()
            answer.cmd = data.int("Cmd", -1)
            answer.requestID = data.string("RequestID")
            if let inner = data.object("Data") {
                answer.ack = inner.int("Ack", -1)
                answer.dataJSON = inner.text
            }
            return .response(answer)
        }
        if topic.contains("sdcp/error") {
            return .error(data?.object("Data")?.int("ErrorCode") ?? 0)
        }
        if topic.contains("sdcp/notice") {
            return .notice
        }
        return nil
    }

    static func parseStatus(_ status: JSONObject) -> SDCPStatus {
        var s = SDCPStatus()
        if let list = status.raw["CurrentStatus"] as? [Any] {
            s.currentStatus = list.compactMap { ($0 as? NSNumber)?.intValue }
        } else if let single = status.number("CurrentStatus") {
            s.currentStatus = [Int(single)]
        }
        s.previousStatus = status.int("PreviousStatus")
        s.tempOfUVLED = status.number("TempOfUVLED")
        s.tempOfBox = status.number("TempOfBox")
        s.tempTargetBox = status.number("TempTargetBox")
        if let print = status.object("PrintInfo") {
            s.print.status = print.int("Status")
            s.print.currentLayer = max(print.int("CurrentLayer"), 0)
            s.print.totalLayer = max(print.int("TotalLayer"), 0)
            s.print.currentTicksMs = max(print.int("CurrentTicks"), 0)
            s.print.totalTicksMs = max(print.int("TotalTicks"), 0)
            s.print.filename = print.string("Filename")
            s.print.errorNumber = print.int("ErrorNumber")
            s.print.taskID = print.string("TaskId")
        }
        return s
    }

    static func parseAttributes(_ attributes: JSONObject) -> SDCPAttributes {
        var a = SDCPAttributes()
        a.name = attributes.string("Name")
        a.machineName = attributes.string("MachineName")
        a.brandName = attributes.string("BrandName")
        a.protocolVersion = attributes.string("ProtocolVersion")
        a.firmwareVersion = attributes.string("FirmwareVersion")
        a.address = attributes.string("MainboardIP")
        a.mainboardID = attributes.string("MainboardID")
        a.buildSize = attributes.string("XYZsize")
        let resolution = attributes.string("Resolution").split(whereSeparator: { "xX*".contains($0) })
        if resolution.count == 2 {
            a.resolutionX = Int(resolution[0]) ?? 0
            a.resolutionY = Int(resolution[1]) ?? 0
        }
        a.capabilities = attributes.strings("Capabilities")
        a.supportFileType = attributes.strings("SupportFileType")
        a.cameraStatus = attributes.int("CameraStatus")
        a.numberOfVideoStreamConnected = attributes.int("NumberOfVideoStreamConnected")
        a.maximumVideoStreamAllowed = attributes.int("MaximumVideoStreamAllowed")
        a.usbDiskStatus = attributes.int("UsbDiskStatus")
        a.remainingMemory = UInt64(max(attributes.number("RemainingMemory") ?? 0, 0))
        a.videoURL = attributes.string("VideoUrl")
        return a
    }

    public static func describeVideoAck(_ ack: Int) -> String {
        switch ack {
        case 0: return ""
        case 1: return "the printer already counts as many viewers as it allows"
        case 2: return "the printer has no camera"
        default: return "the printer could not switch its camera stream on"
        }
    }
}

extension PrinterStatus {
    /// Who the printer is, from its discovery answer (shown until the attributes arrive).
    mutating func apply(_ device: SDCPDevice) {
        if name.isEmpty { name = device.name }
        if brand.isEmpty { brand = device.brandName }
        if model.isEmpty { model = device.machineName }
        serial = device.mainboardID
        if firmware.isEmpty { firmware = device.firmwareVersion }
        protocolName = "SDCP \(device.protocolVersion)"
        if address.isEmpty { address = device.address }
    }

    mutating func apply(_ a: SDCPAttributes) {
        if !a.name.isEmpty { name = a.name }
        if !a.brandName.isEmpty { brand = a.brandName }
        if !a.machineName.isEmpty { model = a.machineName }
        if !a.firmwareVersion.isEmpty { firmware = a.firmwareVersion }
        if !a.address.isEmpty { address = a.address }
        resolutionX = a.resolutionX
        resolutionY = a.resolutionY
        buildVolume = a.buildSize
        fileFormats = a.supportFileType
        capabilities = a.capabilities
        hasCamera = a.cameraStatus == 1
        freeBytes = a.remainingMemory > 0 ? a.remainingMemory : nil
        videoStreamsConnected = a.numberOfVideoStreamConnected
        videoStreamsAllowed = a.maximumVideoStreamAllowed
    }

    mutating func apply(_ s: SDCPStatus) {
        hasStatus = true
        machineStatus = s.machineStatus
        printStatus = s.print.status
        errorNumber = s.print.errorNumber
        fileName = s.print.filename
        currentLayer = s.print.currentLayer
        totalLayer = s.print.totalLayer
        elapsedSeconds = s.print.currentTicksMs / 1000
        remainingSeconds = s.print.totalTicksMs > 0 ? max(s.print.totalTicksMs - s.print.currentTicksMs, 0) / 1000 : nil
        uvLedTemperature = s.tempOfUVLED
        chamberTemperature = s.tempOfBox
        chamberTargetTemperature = s.tempTargetBox
    }
}
