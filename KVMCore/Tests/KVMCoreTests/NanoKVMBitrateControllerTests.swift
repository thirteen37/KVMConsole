import XCTest
@testable import KVMCore

final class NanoKVMBitrateControllerTests: XCTestCase {
    /// Feeds frames at 30 fps from `start` to `end` seconds of device time, each delayed by
    /// `queue(t)` on top of a 200 ms path, and returns every bitrate the controller asked for
    /// with the arrival time of the frame that asked.
    private func run(
        _ controller: NanoKVMBitrateController,
        from start: Double,
        to end: Double,
        queue: (Double) -> Double = { _ in 0 }
    ) -> [(Double, Int)] {
        var changes: [(Double, Int)] = []
        var t = start
        while t < end {
            let arrival = t + 0.2 + queue(t)
            if let kbps = controller.frame(deviceMicros: UInt64(t * 1_000_000), arrival: arrival) {
                changes.append((arrival, kbps))
            }
            t += 1.0 / 30
        }
        return changes
    }

    /// A queue that builds from `start` for just past 2 s, long enough to cross 1 s once.
    private func pulse(at start: Double) -> (Double) -> Double {
        { t in t > start && t < start + 2.1 ? (t - start) / 2 : 0 }
    }

    func test_startsAtTheDeviceDefault() {
        XCTAssertEqual(NanoKVMBitrateController().kbps, 3000)
    }

    func test_steadyDelayChangesNothing() {
        let controller = NanoKVMBitrateController()
        XCTAssertTrue(run(controller, from: 0, to: 60).isEmpty)
    }

    func test_aGrowingQueueStepsDownNoFasterThanEveryFiveSeconds() {
        let controller = NanoKVMBitrateController()
        // From 10 s the delay grows by half a second per second and never drains.
        let changes = run(controller, from: 0, to: 40) { t in max(0, t - 10) / 2 }
        XCTAssertEqual(changes.map(\.1), [2000, 1000, 500])
        XCTAssertEqual(changes[0].0, 12 + 0.2 + 1, accuracy: 0.06)
        XCTAssertGreaterThanOrEqual(changes[1].0 - changes[0].0, 5)
        XCTAssertGreaterThanOrEqual(changes[2].0 - changes[1].0, 5)
        XCTAssertEqual(controller.kbps, 500)
    }

    func test_aClearLinkStepsBackUpAfterThirtySeconds() {
        let controller = NanoKVMBitrateController()
        let down = run(controller, from: 0, to: 13, queue: pulse(at: 10))
        XCTAssertEqual(down.map(\.1), [2000])
        let up = run(controller, from: 13, to: 50)
        XCTAssertEqual(up.map(\.1), [3000])
        XCTAssertEqual(up[0].0 - down[0].0, 30, accuracy: 0.05)
    }

    func test_aFailedStepUpDoublesTheWait() {
        let controller = NanoKVMBitrateController()
        let down = run(controller, from: 0, to: 13, queue: pulse(at: 10))
        XCTAssertEqual(run(controller, from: 13, to: 45).map(\.1), [3000])
        // The step up brings the queue back within 15 s, so it goes down again...
        let failed = run(controller, from: 45, to: 50, queue: pulse(at: 46))
        XCTAssertEqual(failed.map(\.1), [2000])
        XCTAssertGreaterThan(failed[0].0, down[0].0)
        // ...and the next step up needs 60 s of clear link, not 30.
        XCTAssertTrue(run(controller, from: 50, to: failed[0].0 + 59.5).isEmpty)
        let up = run(controller, from: failed[0].0 + 59.5, to: failed[0].0 + 62)
        XCTAssertEqual(up.map(\.1), [3000])
        XCTAssertEqual(up[0].0 - failed[0].0, 60, accuracy: 0.05)
    }

    func test_aLostStreamStepsDownAndTheLevelSurvivesTheReconnect() {
        let controller = NanoKVMBitrateController()
        controller.streamLost()
        XCTAssertEqual(controller.kbps, 2000)
        controller.streamLost()
        controller.streamLost()
        controller.streamLost()
        XCTAssertEqual(controller.kbps, 500)
        // A new stream starts with no history: its first frames set the baseline.
        controller.streamStarted()
        XCTAssertTrue(run(controller, from: 100, to: 110).isEmpty)
    }
}
