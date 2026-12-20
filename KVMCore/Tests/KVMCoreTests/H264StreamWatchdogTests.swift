import XCTest
@testable import KVMCore

final class H264StreamWatchdogTests: XCTestCase {
    func test_noFrameAtAllReportsFirstFrameTimeout() async {
        let watchdog = H264StreamWatchdog(timeout: .milliseconds(50))

        let error = await watchdog.waitForStall()

        XCTAssertEqual(error, .firstFrameTimedOut)
    }

    /// The NanoKVM can drop the video connection mid-stream without URLSession ever
    /// reporting it; silence after frames have flowed must surface as a stall.
    func test_framesThenSilenceReportsStall() async throws {
        // Wide margins: the feeder's sleep may overrun by up to 700 ms on a busy CI runner
        // before the frame lands too late to extend the deadline.
        let watchdog = H264StreamWatchdog(timeout: .seconds(1))
        let started = ContinuousClock.now
        watchdog.frameArrived()
        let feeder = Task {
            try await Task.sleep(for: .milliseconds(300))
            watchdog.frameArrived()
        }

        let error = await watchdog.waitForStall()

        XCTAssertEqual(error, .streamStalled)
        // The second frame pushed the deadline past the first frame's timeout.
        XCTAssertGreaterThan(started.duration(to: .now), .milliseconds(1_200))
        try await feeder.value
    }

    func test_cancellationReturnsNil() async {
        let watchdog = H264StreamWatchdog(timeout: .seconds(10))
        let task = Task { await watchdog.waitForStall() }

        task.cancel()

        let error = await task.value
        XCTAssertNil(error)
    }
}
