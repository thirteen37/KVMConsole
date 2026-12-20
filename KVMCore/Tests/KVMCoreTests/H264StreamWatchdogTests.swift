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
        let watchdog = H264StreamWatchdog(timeout: .milliseconds(100))
        let feeder = Task {
            for _ in 0..<5 {
                watchdog.frameArrived()
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        let started = ContinuousClock.now

        let error = await watchdog.waitForStall()

        XCTAssertEqual(error, .streamStalled)
        // Frames kept it alive well past a single timeout.
        XCTAssertGreaterThan(started.duration(to: .now), .milliseconds(200))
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
