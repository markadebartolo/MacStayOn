import XCTest

final class ResourceHealthTests: XCTestCase {
    private let hour: TimeInterval = 3600

    func testNormalNumbersAreHealthy() {
        XCTAssertFalse(ResourceHealth.isUnhealthy(.init(openFiles: 40, threads: 10)))
        XCTAssertFalse(ResourceHealth.isUnhealthy(.init(openFiles: 500, threads: 100)))
    }

    func testTheNumbersSeenWhenTurnOnFailedAreUnhealthy() {
        // 1.5.8 after four days: 4,914 open files and 126 threads.
        XCTAssertTrue(ResourceHealth.isUnhealthy(.init(openFiles: 4914, threads: 126)))
        XCTAssertTrue(ResourceHealth.isUnhealthy(.init(openFiles: 600, threads: 10)), "caught long before the limit")
        XCTAssertTrue(ResourceHealth.isUnhealthy(.init(openFiles: 40, threads: 101)))
    }

    func testRestartsOnlyWhenItCannotInterruptAnything() {
        XCTAssertTrue(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 2, isBusy: false, uptime: 5 * hour, sinceLastRestart: nil))
        XCTAssertFalse(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 2, isBusy: true, uptime: 5 * hour, sinceLastRestart: nil),
            "never while Stay Awake is on, a Turn On is in progress, or the menu is open")
    }

    func testOneHighReadingIsNotEnough() {
        XCTAssertFalse(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 1, isBusy: false, uptime: 5 * hour, sinceLastRestart: nil))
    }

    func testCannotBecomeARestartLoop() {
        XCTAssertFalse(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 5, isBusy: false, uptime: 10 * 60, sinceLastRestart: nil),
            "a fresh launch is never restarted")
        XCTAssertFalse(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 5, isBusy: false, uptime: 5 * hour, sinceLastRestart: 2 * hour),
            "at most once every six hours")
        XCTAssertTrue(ResourceHealth.shouldRestart(
            unhealthyReadingsInARow: 5, isBusy: false, uptime: 5 * hour, sinceLastRestart: 7 * hour))
    }

    func testMeasuresThisProcess() {
        let reading = ResourceHealth.currentReading()
        XCTAssertGreaterThanOrEqual(reading.openFiles, 3)
        XCTAssertGreaterThanOrEqual(reading.threads, 1)
        let extra = open("/dev/null", O_RDONLY)
        XCTAssertEqual(ResourceHealth.openFileCount(), reading.openFiles + 1)
        close(extra)
    }
}
