import XCTest
@testable import KVMCore

final class StreamStatsMeterTests: XCTestCase {
    func test_snapshotReportsRatesOverTheWindowAndStartsANewOne() {
        let start = ContinuousClock.now
        let meter = StreamStatsMeter(now: start)
        for _ in 0..<12 { meter.recordFrame() }
        meter.recordBytes(250_000)
        meter.recordRoundTrip(.milliseconds(280))

        let snapshot = meter.takeSnapshot(now: start + .milliseconds(500))

        XCTAssertEqual(snapshot.framesPerSecond, 24, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(snapshot.bitsPerSecond), 4_000_000, accuracy: 0.001)
        XCTAssertEqual(snapshot.roundTrip, .milliseconds(280))

        let next = meter.takeSnapshot(now: start + .milliseconds(1500))
        XCTAssertEqual(next.framesPerSecond, 0)
        XCTAssertEqual(next.bitsPerSecond, 0, "a source that reported bytes keeps reporting a rate")
        XCTAssertEqual(next.roundTrip, .milliseconds(280), "the last round trip stays until replaced")
    }

    func test_sourcesWithoutByteCountsReportNoBitrate() {
        let start = ContinuousClock.now
        let meter = StreamStatsMeter(now: start)
        meter.recordFrame()

        let snapshot = meter.takeSnapshot(now: start + .seconds(1))

        XCTAssertNil(snapshot.bitsPerSecond)
        XCTAssertNil(snapshot.roundTrip)
    }

    func test_summaryFormatsWhatIsKnown() {
        let full = StreamStatsMeter.Snapshot(framesPerSecond: 23.6, bitsPerSecond: 3_240_000, roundTrip: .milliseconds(281))
        XCTAssertEqual(full.summary, "24 fps · 3.2 Mb/s · 281 ms")

        let framesOnly = StreamStatsMeter.Snapshot(framesPerSecond: 5, bitsPerSecond: nil, roundTrip: nil)
        XCTAssertEqual(framesOnly.summary, "5 fps")

        let slow = StreamStatsMeter.Snapshot(framesPerSecond: 2, bitsPerSecond: 640_000, roundTrip: nil)
        XCTAssertEqual(slow.summary, "2 fps · 640 kb/s")
    }
}
