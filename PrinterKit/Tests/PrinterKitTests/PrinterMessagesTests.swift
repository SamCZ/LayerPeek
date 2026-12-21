import XCTest
@testable import PrinterKit

final class PrinterMessagesTests: XCTestCase {
    // MARK: - SDCP (UniFormation GK3 Pro)

    func testDiscoveryAnswer() {
        let text = ###"{"Id":"##BOARD_INFORMATION_SDCP_ID##","Data":{"Name":"3D Printer","MachineName":"GK3Pro","BrandName":"UniFormation GK3","MainboardIP":"192.168.10.51","MainboardID":"0123456789abcdef","ProtocolVersion":"V3.0.0","FirmwareVersion":"V1.4.5"}}"###
        let device = SDCPMessages.parseDiscovery(Data(text.utf8))
        XCTAssertEqual(device?.id, "##BOARD_INFORMATION_SDCP_ID##")
        XCTAssertEqual(device?.mainboardID, "0123456789abcdef")
        XCTAssertEqual(device?.machineName, "GK3Pro")
        XCTAssertEqual(device?.address, "192.168.10.51")
        XCTAssertEqual(device?.isV3, true)
        XCTAssertNil(SDCPMessages.parseDiscovery(Data("M99999".utf8)), "our own question echoed back is not an answer")
        XCTAssertNil(SDCPMessages.parseDiscovery(Data(#"{"Id":"x","Data":{"Name":"no board id"}}"#.utf8)))
    }

    func testRequestIsWrittenTheWayThePrinterExpects() throws {
        var device = SDCPDevice()
        device.id = "##BOARD_INFORMATION_SDCP_ID##"
        device.mainboardID = "0123456789abcdef"
        let text = SDCPMessages.makeRequest(device: device, cmd: SDCPCommand.videoStream, dataJSON: #"{"Enable":1}"#, requestID: "abc", timeStampMs: 1_796_561_000_123)
        XCTAssertEqual(text, ###"{"Id":"##BOARD_INFORMATION_SDCP_ID##","Data":{"Cmd":386,"Data":{"Enable":1},"RequestID":"abc","MainboardID":"0123456789abcdef","TimeStamp":1796561000123,"From":1}}"###)
        // Something that is not an object is never passed on.
        let empty = SDCPMessages.makeRequest(device: device, cmd: 0, dataJSON: "nonsense", requestID: "r", timeStampMs: 1)
        XCTAssertTrue(empty.contains(#""Cmd":0,"Data":{},"#))
        XCTAssertEqual(SDCPMessages.makeID().count, 32)
        XCTAssertNotEqual(SDCPMessages.makeID(), SDCPMessages.makeID())
    }

    func testStatusOfAFinishedJob() {
        let text = #"{"Status":{"CurrentStatus":[0],"PreviousStatus":1,"PrintInfo":{"Status":9,"CurrentLayer":2665,"TotalLayer":2665,"CurrentTicks":46224000,"TotalTicks":47910000,"Filename":"gear_housing_v04_fine.ctb","ErrorNumber":0,"TaskId":"5f0e"}},"MainboardID":"0123456789abcdef","TimeStamp":1796561000,"Topic":"sdcp/status/0123456789abcdef"}"#
        guard case .status(let status)? = SDCPMessages.parseMessage(text) else { return XCTFail("not read as a status") }
        XCTAssertEqual(status.machineStatus, 0)
        XCTAssertEqual(status.print.status, 9)
        XCTAssertEqual(status.print.currentTicksMs, 46_224_000)
        XCTAssertNil(status.tempOfUVLED, "this printer reports no temperatures")

        var shown = PrinterStatus()
        shown.reachable = true
        shown.apply(status)
        XCTAssertEqual(shown.activity, .finished)
        XCTAssertEqual(shown.headline, "Finished")
        XCTAssertEqual(shown.fileName, "gear_housing_v04_fine.ctb")
        XCTAssertEqual(shown.elapsedSeconds, 46224, "SDCP counts in milliseconds")
        XCTAssertEqual(shown.progress, 1)
        XCTAssertNil(shown.timeLeft, "nothing is left of a job that is over, whatever the estimate still says")
        XCTAssertTrue(shown.hasJob)
    }

    func testStatusWhilePrinting() {
        let text = #"{"Status":{"CurrentStatus":[1],"PrintInfo":{"Status":3,"CurrentLayer":500,"TotalLayer":2000,"CurrentTicks":3600000,"TotalTicks":14400000,"Filename":"part.ctb","ErrorNumber":0}},"Topic":"sdcp/status/x"}"#
        guard case .status(let status)? = SDCPMessages.parseMessage(text) else { return XCTFail() }
        var shown = PrinterStatus()
        shown.reachable = true
        shown.apply(status)
        XCTAssertEqual(shown.activity, .printing)
        XCTAssertEqual(shown.stepDescription, "Exposing")
        XCTAssertEqual(shown.progress ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(shown.elapsedSeconds, 3600)
        XCTAssertEqual(shown.timeLeft, 10800)
    }

    func testAttributes() {
        let text = #"{"Attributes":{"Name":"3D Printer","MachineName":"GK3Pro","BrandName":"UniFormation GK3","ProtocolVersion":"V3.0.0","FirmwareVersion":"V1.4.5","Resolution":"15120x6230","XYZsize":"211.68x118.37x240","MainboardIP":"192.168.10.51","MainboardID":"0123456789abcdef","NumberOfVideoStreamConnected":2,"MaximumVideoStreamAllowed":2,"CameraStatus":1,"UsbDiskStatus":1,"RemainingMemory":4393533440,"Capabilities":["FILE_TRANSFER","PRINT_CONTROL","VIDEO_STREAM"],"SupportFileType":["CTB","JXS"]},"Topic":"sdcp/attributes/0123456789abcdef"}"#
        guard case .attributes(let attributes)? = SDCPMessages.parseMessage(text) else { return XCTFail("not read as attributes") }
        XCTAssertEqual(attributes.resolutionX, 15120)
        XCTAssertEqual(attributes.resolutionY, 6230)
        XCTAssertEqual(attributes.numberOfVideoStreamConnected, 2)
        XCTAssertEqual(attributes.supportFileType, ["CTB", "JXS"])

        var shown = PrinterStatus()
        shown.apply(attributes)
        XCTAssertEqual(shown.model, "GK3Pro")
        XCTAssertEqual(shown.firmware, "V1.4.5")
        XCTAssertEqual(shown.videoStreamsConnected, 2)
        XCTAssertEqual(shown.videoStreamsAllowed, 2)
        XCTAssertEqual(shown.hasCamera, true)
        XCTAssertEqual(shown.freeBytes, 4_393_533_440)
    }

    func testAnswersToTheCameraRequest() {
        let granted = #"{"Id":"x","Data":{"Cmd":386,"Data":{"Ack":0,"VideoUrl":"rtsp://192.168.10.51:554/video"},"RequestID":"abc","MainboardID":"m","TimeStamp":1},"Topic":"sdcp/response/m"}"#
        guard case .response(let yes)? = SDCPMessages.parseMessage(granted) else { return XCTFail() }
        XCTAssertEqual(yes.cmd, 386)
        XCTAssertEqual(yes.ack, 0)
        XCTAssertEqual(yes.requestID, "abc")
        XCTAssertEqual(yes.videoURL, "rtsp://192.168.10.51:554/video")

        // What the printer says once it counts two viewers - for ever, if they left without a goodbye.
        let refused = #"{"Id":"x","Data":{"Cmd":386,"Data":{"Ack":1},"RequestID":"abd","MainboardID":"m","TimeStamp":1},"Topic":"sdcp/response/m"}"#
        guard case .response(let no)? = SDCPMessages.parseMessage(refused) else { return XCTFail() }
        XCTAssertEqual(no.ack, 1)
        XCTAssertEqual(no.videoURL, "")
        XCTAssertFalse(SDCPMessages.describeVideoAck(1).isEmpty)
        XCTAssertEqual(SDCPMessages.describeVideoAck(0), "")
    }

    func testOtherMessages() {
        XCTAssertEqual(SDCPMessages.parseMessage(#"{"Topic":"sdcp/notice/m","Data":{}}"#), .notice)
        XCTAssertEqual(SDCPMessages.parseMessage(#"{"Topic":"sdcp/error/m","Data":{"Data":{"ErrorCode":3}}}"#), .error(3))
        XCTAssertNil(SDCPMessages.parseMessage("not json"))
        XCTAssertNil(SDCPMessages.parseMessage(#"{"Topic":"something/else"}"#))
    }

    // MARK: - Pausing, resuming, stopping

    func testRequestsForARunningPrint() {
        var device = SDCPDevice()
        device.id = "x"
        device.mainboardID = "m"
        XCTAssertEqual(SDCPMessages.makeRequest(device: device, cmd: SDCPCommand.print(.pause), requestID: "r", timeStampMs: 5),
                       #"{"Id":"x","Data":{"Cmd":129,"Data":{},"RequestID":"r","MainboardID":"m","TimeStamp":5,"From":1}}"#)
        XCTAssertEqual(SDCPCommand.print(.stop), 130)
        XCTAssertEqual(SDCPCommand.print(.resume), 131)

        let agreed = #"{"Id":"x","Data":{"Cmd":129,"Data":{"Ack":0},"RequestID":"r","MainboardID":"m","TimeStamp":1},"Topic":"sdcp/response/m"}"#
        guard case .response(let answer)? = SDCPMessages.parseMessage(agreed) else { return XCTFail() }
        XCTAssertEqual(answer.cmd, 129)
        XCTAssertEqual(answer.ack, 0)
        XCTAssertEqual(answer.requestID, "r")
    }

    func testWhatCanBeAskedOfAJob() {
        var status = PrinterStatus()
        XCTAssertEqual(status.possibleCommands, [], "a printer that is not heard from is asked nothing")
        status.reachable = true
        status.hasStatus = true
        XCTAssertEqual(status.possibleCommands, [], "idle")
        status.machineStatus = 1
        status.printStatus = 3
        XCTAssertEqual(status.possibleCommands, [.pause, .stop])
        status.printStatus = 10
        XCTAssertEqual(status.possibleCommands, [.pause, .stop], "checking the file: a job all the same")
        status.printStatus = 5
        XCTAssertEqual(status.possibleCommands, [.stop], "pausing")
        status.printStatus = 6
        XCTAssertEqual(status.possibleCommands, [.resume, .stop])
        for over in [7, 8, 9] {
            status.printStatus = over
            XCTAssertEqual(status.possibleCommands, [], "stopping, stopped, finished")
        }
        status.printStatus = 3
        status.errorNumber = 2
        XCTAssertEqual(status.possibleCommands, [.stop], "a print in trouble can only be stopped")
        status.errorNumber = 0
        status.machineStatus = 2
        XCTAssertEqual(status.possibleCommands, [], "receiving a file")
        status.machineStatus = 1
        status.reachable = false
        XCTAssertEqual(status.possibleCommands, [], "what it was doing when it was last heard from does not count")
    }

    func testWhatAReportShowsAsDone() {
        var status = PrinterStatus()
        status.reachable = true
        status.hasStatus = true
        status.machineStatus = 1
        status.fileName = "hull.ctb"
        status.totalLayer = 1200
        status.printStatus = 3
        XCTAssertTrue(status.shows(.resume))
        XCTAssertFalse(status.shows(.pause))
        XCTAssertFalse(status.shows(.stop))
        for pausing in [5, 6] {
            status.printStatus = pausing
            XCTAssertTrue(status.shows(.pause))
            XCTAssertFalse(status.shows(.resume))
            XCTAssertFalse(status.shows(.stop))
        }
        for stopping in [7, 8] {
            status.printStatus = stopping
            XCTAssertTrue(status.shows(.stop))
            XCTAssertFalse(status.shows(.pause))
        }
        status.machineStatus = 0
        XCTAssertTrue(status.shows(.stop), "stopped and back to idle")
        status.printStatus = 0
        XCTAssertTrue(status.shows(.stop), "a printer that forgot the job altogether")
        status.printStatus = 9
        XCTAssertFalse(status.shows(.stop), "it finished: that is not a stop")
        status.machineStatus = 1
        status.printStatus = 6
        status.reachable = false
        XCTAssertFalse(status.shows(.pause), "a printer that is not heard from shows nothing")
    }

    func testWhichPrintersAreAsked() {
        var status = PrinterStatus()
        status.reachable = true
        status.hasStatus = true
        status.machineStatus = 1
        status.printStatus = 3
        let gk3 = PrinterConfig(name: "GK3 Pro", host: "192.168.10.51", kind: .sdcp)
        let jupiter = PrinterConfig(name: "Jupiter 2", host: "192.168.10.50", kind: .elegooHTTP)
        XCTAssertEqual(gk3.commands(for: status), [.pause, .stop], "before the printer has listed what it can do")
        status.capabilities = ["FILE_TRANSFER", "PRINT_CONTROL", "VIDEO_STREAM"]
        XCTAssertEqual(gk3.commands(for: status), [.pause, .stop])
        XCTAssertEqual(jupiter.commands(for: status), [], "its interface gives a session to one address only")
        status.capabilities = ["FILE_TRANSFER"]
        XCTAssertEqual(gk3.commands(for: status), [], "a printer that says it takes no print control")
    }

    func testTheElegooInterfaceIsNeverSentARequestForThePrint() async {
        // (192.0.2.1 is an address set aside for examples. Nothing is sent there: the monitor is not even started.)
        let monitor = PrinterMonitor(config: PrinterConfig(name: "Jupiter 2", host: "192.0.2.1", kind: .elegooHTTP))
        do {
            try await monitor.perform(.stop)
            XCTFail("this must be refused before anything is sent")
        } catch {
            XCTAssertTrue(error is PrinterError)
        }
    }

    // MARK: - ELEGOO HTTP (Jupiter 2)

    func testElegooIdentityAndStatus() throws {
        let info = JSONObject(text: #"{"name":"Jupiter","brand":"ELEGOO","model":"ELEGOO Jupiter 2","sn":"J2SN","APIProtocol":"0.0.1","firmware":"01.00.02.25","resolutionX":15120,"resolutionY":6230,"camera":true,"capabilities":["FILE_TRANSFER"],"file_support":["GOO 5.0"],"binder":"192.168.10.30"}"#)!
        var shown = PrinterStatus()
        try ElegooClient.apply(info: info, to: &shown, host: "192.168.10.50")
        XCTAssertEqual(shown.model, "ELEGOO Jupiter 2")
        XCTAssertEqual(shown.protocolName, "ELEGOO API 0.0.1")
        XCTAssertEqual(shown.address, "192.168.10.50")
        XCTAssertEqual(shown.fileFormats, ["GOO 5.0"])
        XCTAssertEqual(shown.hasCamera, true)

        shown.reachable = true
        let idle = JSONObject(text: #"{"status":{"CurrentStatus":0,"TempOfUVLED":17,"TempOfResin":18,"TempOfResinTarget":30,"PrintInfo":{"Status":0,"ErrorNumber":0,"Filename":"","CurrentLayer":0,"TotalLayer":0,"CurrentTicks":0,"LeftTicks":0}}}"#)!
        ElegooClient.apply(status: idle, to: &shown)
        XCTAssertEqual(shown.activity, .idle)
        XCTAssertEqual(shown.resinTemperature, 18)
        XCTAssertEqual(shown.resinTargetTemperature, 30)
        XCTAssertEqual(shown.uvLedTemperature, 17)
        XCTAssertNil(shown.progress)
        XCTAssertFalse(shown.hasJob)

        let printing = JSONObject(text: #"{"status":{"CurrentStatus":1,"TempOfResin":29.5,"PrintInfo":{"Status":18,"ErrorNumber":0,"Filename":"hull.goo","CurrentLayer":30,"TotalLayer":120,"CurrentTicks":900,"LeftTicks":2700}}}"#)!
        ElegooClient.apply(status: printing, to: &shown)
        XCTAssertEqual(shown.activity, .printing)
        XCTAssertEqual(shown.stepDescription, "Warming the resin")
        XCTAssertEqual(shown.elapsedSeconds, 900, "this interface counts in seconds")
        XCTAssertEqual(shown.timeLeft, 2700)
        XCTAssertEqual(shown.progress ?? 0, 0.25, accuracy: 0.0001)

        let failing = JSONObject(text: #"{"status":{"CurrentStatus":1,"PrintInfo":{"Status":3,"ErrorNumber":3,"Filename":"hull.goo","CurrentLayer":30,"TotalLayer":120,"CurrentTicks":900,"LeftTicks":2700}}}"#)!
        ElegooClient.apply(status: failing, to: &shown)
        XCTAssertEqual(shown.activity, .error)
        XCTAssertFalse(PrinterStatus.describePrintError(3).isEmpty)
    }

    func testSomethingElseOnPort8080IsNotTakenForAPrinter() {
        var shown = PrinterStatus()
        XCTAssertThrowsError(try ElegooClient.apply(info: JSONObject(text: #"{"hello":"world"}"#)!, to: &shown, host: "192.168.10.1"))
    }

    // MARK: - What is shown

    func testOfflineAndUnknownStates() {
        var shown = PrinterStatus()
        XCTAssertEqual(shown.activity, .offline)
        XCTAssertEqual(shown.headline, "Offline")
        shown.reachable = true
        XCTAssertEqual(shown.activity, .busy)
        XCTAssertEqual(shown.headline, "Connected", "reachable, but it has not said what it is doing")
        shown.hasStatus = true
        shown.machineStatus = 2
        XCTAssertEqual(shown.headline, "Receiving a file")
        XCTAssertNil(shown.stepDescription)
    }

    func testAddressesAndCameraDefaults() {
        XCTAssertEqual(PrinterConfig.splitHost(" 192.168.10.50:8080 ").host, "192.168.10.50")
        XCTAssertEqual(PrinterConfig.splitHost("192.168.10.50:8080").port, 8080)
        XCTAssertNil(PrinterConfig.splitHost("printer.local").port)
        XCTAssertEqual(PrinterKind.elegooHTTP.defaultCameraURL(host: "192.168.10.50:8080")?.absoluteString, "rtsp://192.168.10.50:8554/camera")
        XCTAssertEqual(PrinterKind.sdcp.defaultCameraURL(host: "192.168.10.51")?.absoluteString, "rtsp://192.168.10.51:554/video")
    }

    func testConfigurationIsStoredAndReadBack() throws {
        let config = PrinterConfig(name: "GK3 Pro", host: "192.168.10.51", kind: .sdcp, cameraURL: "", cameraEnabled: false)
        let copy = try JSONDecoder().decode(PrinterConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(copy, config)
    }

    func testQuotingForJSON() {
        XCTAssertEqual(jsonQuoted("a\"b\\c\nd"), #""a\"b\\c\nd""#)
        XCTAssertEqual(jsonQuoted("\u{01}"), "\"\\u0001\"")
    }
}
