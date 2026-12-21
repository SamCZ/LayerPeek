import XCTest
@testable import PrinterKit

final class StatusChangesTests: XCTestCase {
    private let printer = UUID()

    /// A printer saying this: `machine` 0 idle / 1 printing / 2 receiving a file, `print` the step or the way the job ended.
    private func status(machine: Int, print: Int = 0, file: String = "", layer: Int = 0, of total: Int = 0,
                        elapsed: Int = 0, left: Int? = nil, error: Int = 0) -> PrinterStatus {
        var s = PrinterStatus()
        s.reachable = true
        s.hasStatus = true
        s.machineStatus = machine
        s.printStatus = print
        s.fileName = file
        s.currentLayer = layer
        s.totalLayer = total
        s.elapsedSeconds = elapsed
        s.remainingSeconds = left
        s.errorNumber = error
        return s
    }

    private var unreachable: PrinterStatus {
        var s = PrinterStatus()
        s.error = "did not answer"
        return s
    }

    func testTheFirstReportIsNoChange() {
        var tracker = StatusChangeTracker()
        XCTAssertNil(tracker.observe(status(machine: 1, print: 9, file: "old.ctb", layer: 10, of: 10), printer: printer),
                     "a print that was over before the app ever looked is not news")
        XCTAssertEqual(tracker.sightings[printer.uuidString], PrinterSighting(activity: .finished, fileName: "old.ctb"))
    }

    func testAPrintFromStartToFinish() {
        var tracker = StatusChangeTracker()
        XCTAssertNil(tracker.observe(status(machine: 0), printer: printer))

        let started = status(machine: 1, print: 10, file: "hull.goo", layer: 0, of: 120, left: 3600)
        let start = tracker.observe(started, printer: printer)
        XCTAssertEqual(start, StatusChange(from: PrinterSighting(activity: .idle), to: .printing))
        XCTAssertEqual(start?.sentence(started), "Started printing: hull.goo, about 1 h 00 min left")

        // Layer after layer: lowering, exposing, lifting. None of that is a change.
        for step in [1, 2, 3, 4, 18, 13, 3] {
            XCTAssertNil(tracker.observe(status(machine: 1, print: step, file: "hull.goo", layer: 50, of: 120, left: 1800), printer: printer))
        }

        let done = status(machine: 1, print: 9, file: "hull.goo", layer: 120, of: 120, elapsed: 3725)
        let end = tracker.observe(done, printer: printer)
        XCTAssertEqual(end?.to, .finished)
        XCTAssertEqual(end?.sentence(done), "Print finished: hull.goo, after 1 h 02 min")

        // The machine goes idle and still remembers the job: the same "finished", told once.
        XCTAssertNil(tracker.observe(status(machine: 0, print: 9, file: "hull.goo", layer: 120, of: 120, elapsed: 3725), printer: printer))
        XCTAssertNil(tracker.observe(done, printer: printer))
    }

    func testPauseResumeStopAndError() {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 1, print: 3, file: "a.ctb", layer: 5, of: 100), printer: printer)

        let pausing = status(machine: 1, print: 5, file: "a.ctb", layer: 6, of: 100)
        XCTAssertEqual(tracker.observe(pausing, printer: printer)?.sentence(pausing), "Paused: a.ctb, layer 6 of 100")
        XCTAssertNil(tracker.observe(status(machine: 1, print: 6, file: "a.ctb", layer: 6, of: 100), printer: printer), "pausing, then paused: one change")

        let again = status(machine: 1, print: 3, file: "a.ctb", layer: 6, of: 100, left: 600)
        XCTAssertEqual(tracker.observe(again, printer: printer)?.sentence(again), "Printing again: a.ctb, about 10 min left")

        let failing = status(machine: 1, print: 3, file: "a.ctb", layer: 7, of: 100, error: 2)
        XCTAssertEqual(tracker.observe(failing, printer: printer)?.sentence(failing), "Print error: a.ctb. The file could not be read")

        let stopping = status(machine: 1, print: 7, file: "a.ctb", layer: 7, of: 100)
        XCTAssertEqual(tracker.observe(stopping, printer: printer)?.sentence(stopping), "Print stopped: a.ctb, layer 7 of 100")
        XCTAssertNil(tracker.observe(status(machine: 0, print: 8, file: "a.ctb", layer: 7, of: 100), printer: printer), "stopping, then stopped: one change")

        let cleared = status(machine: 0)
        XCTAssertEqual(tracker.observe(cleared, printer: printer)?.sentence(cleared), "Idle")
    }

    func testNotBeingHeardFromIsNoChange() {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 1, print: 3, file: "a.ctb", layer: 5, of: 100), printer: printer)
        XCTAssertNil(tracker.observe(unreachable, printer: printer), "the phone left the house: nothing is known, nothing is told")

        var connectedOnly = PrinterStatus()
        connectedOnly.reachable = true
        XCTAssertNil(tracker.observe(connectedOnly, printer: printer), "reachable, but it has not said what it is doing")

        XCTAssertNil(tracker.observe(status(machine: 1, print: 4, file: "a.ctb", layer: 40, of: 100), printer: printer), "back, and still at it")
        XCTAssertNil(tracker.observe(unreachable, printer: printer))
        let done = status(machine: 0, print: 9, file: "a.ctb", layer: 100, of: 100, elapsed: 7200)
        XCTAssertEqual(tracker.observe(done, printer: printer)?.to, .finished, "what happened while it was out of reach is told when it is back")
    }

    func testAPrinterThatGoesStraightBackToIdle() {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 1, print: 3, file: "hull.goo", layer: 119, of: 120), printer: printer)
        let idle = status(machine: 0)
        let change = tracker.observe(idle, printer: printer)
        XCTAssertEqual(change?.to, .idle)
        XCTAssertEqual(change?.sentence(idle), "Print ended: hull.goo", "the idle printer has forgotten the file; the app has not")
    }

    func testAnotherJobUnderTheSameWord() {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 0, print: 9, file: "first.ctb", layer: 10, of: 10), printer: printer)
        // Nobody looked while the second job ran from start to end.
        let second = status(machine: 0, print: 9, file: "second.ctb", layer: 20, of: 20, elapsed: 600)
        XCTAssertEqual(tracker.observe(second, printer: printer)?.sentence(second), "Print finished: second.ctb, after 10 min")
        XCTAssertNil(tracker.observe(second, printer: printer))

        // A name that only turns up after the job began is the same job.
        var other = StatusChangeTracker()
        _ = other.observe(status(machine: 1, print: 10, file: "", of: 0), printer: printer)
        XCTAssertNil(other.observe(status(machine: 1, print: 3, file: "late-name.goo", layer: 1, of: 50), printer: printer))
    }

    func testOtherMachineStates() {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 0), printer: printer)
        let receiving = status(machine: 2)
        XCTAssertEqual(tracker.observe(receiving, printer: printer)?.sentence(receiving), "Receiving a file")
        XCTAssertNil(tracker.observe(status(machine: 4), printer: printer), "one kind of busy after another is not told apart")
    }

    func testPrintersAreKeptApartAndForgotten() {
        var tracker = StatusChangeTracker()
        let other = UUID()
        _ = tracker.observe(status(machine: 0), printer: printer)
        XCTAssertNil(tracker.observe(status(machine: 1, print: 3, file: "b.ctb", layer: 1, of: 9), printer: other), "the other printer's first report")
        XCTAssertNotNil(tracker.observe(status(machine: 1, print: 3, file: "a.ctb", layer: 1, of: 9), printer: printer))

        tracker.forget(printer)
        XCTAssertNil(tracker.observe(status(machine: 0), printer: printer), "a forgotten printer starts over")
    }

    func testWhatWasSeenSurvivesBeingStored() throws {
        var tracker = StatusChangeTracker()
        _ = tracker.observe(status(machine: 1, print: 3, file: "a.ctb", layer: 5, of: 100), printer: printer)
        let stored = try JSONEncoder().encode(tracker)
        var restored = try JSONDecoder().decode(StatusChangeTracker.self, from: stored)
        XCTAssertEqual(restored, tracker)
        // The app was not running when the print ended; the next look tells.
        XCTAssertEqual(restored.observe(status(machine: 0, print: 9, file: "a.ctb", layer: 100, of: 100), printer: printer)?.to, .finished)
    }

    func testDurations() {
        XCTAssertEqual(PrinterStatus.describeDuration(45), "45 s")
        XCTAssertEqual(PrinterStatus.describeDuration(12 * 60 + 5), "12 min")
        XCTAssertEqual(PrinterStatus.describeDuration(3 * 3600 + 5 * 60), "3 h 05 min")
        XCTAssertEqual(PrinterStatus.describeDuration(-3), "0 s")
    }
}
