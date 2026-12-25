import Foundation
import XCTest
@testable import KVMCore

final class RFBAppleHEVCDepacketizerTests: XCTestCase {
    // Two-byte HEVC NAL headers: type << 1, then temporal id 1.
    private let vps = Data([0x40, 0x01, 0xa1])
    private let sps = Data([0x42, 0x01, 0xa2])
    private let pps = Data([0x44, 0x01, 0xa3])
    private let idr = Data([0x26, 0x01]) + Data(repeating: 0xee, count: 10) // IDR_W_RADL, 19
    private let trail = Data([0x02, 0x01, 0x77]) // TRAIL_R, 1

    private func packet(_ sequence: UInt16, _ payload: Data, marker: Bool = false, timestamp: UInt32 = 900, ssrc: UInt32 = 5, refresh: Bool = false) -> RFBAppleRTP {
        RFBAppleRTP(payloadType: 100, marker: marker, sequence: sequence, timestamp: timestamp, ssrc: ssrc, refresh: refresh, payload: payload)
    }

    private func aggregation(_ units: [Data]) -> Data {
        units.reduce(Data([0x60, 0x01])) { $0 + Data([UInt8(($1.count) >> 8), UInt8($1.count & 0xff)]) + $1 }
    }

    /// FU fragments of `unit`: its header folded into the FU's, S on the first, E on the last.
    private func fragments(_ unit: Data, sizes: [Int]) -> [Data] {
        let type = (unit[0] >> 1) & 0x3f
        var body = unit.dropFirst(2)
        return sizes.enumerated().map { index, size in
            var header = type
            if index == 0 { header |= 0x80 }
            if index == sizes.count - 1 { header |= 0x40 }
            let part = body.prefix(size)
            body = body.dropFirst(size)
            return Data([0x62, 0x01, header]) + part
        }
    }

    func test_singleUnitsUpToTheMarkerAreOnePicture() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertNil(depacketizer.push(packet(1, vps)))
        XCTAssertNil(depacketizer.push(packet(2, sps)))
        XCTAssertNil(depacketizer.push(packet(3, pps)))
        let picture = depacketizer.push(packet(4, idr, marker: true))
        XCTAssertEqual(picture?.nalUnits, [vps, sps, pps, idr])
        XCTAssertEqual(picture?.isKeyframe, true)
        XCTAssertFalse(depacketizer.needsKeyframe)

        XCTAssertEqual(depacketizer.push(packet(5, trail, marker: true, timestamp: 1700))?.nalUnits, [trail])
    }

    func test_anAggregationAndFragmentsAreTakenApart() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertNil(depacketizer.push(packet(10, aggregation([vps, sps, pps]))))
        let parts = fragments(idr, sizes: [4, 4, 2])
        XCTAssertNil(depacketizer.push(packet(11, parts[0])))
        XCTAssertNil(depacketizer.push(packet(12, parts[1])))
        let picture = depacketizer.push(packet(13, parts[2], marker: true))
        XCTAssertEqual(picture?.nalUnits, [vps, sps, pps, idr])
        XCTAssertEqual(picture?.isKeyframe, true)
    }

    /// The stream can start, or the socket open, behind its IDR: nothing before one decodes.
    func test_picturesBeforeTheFirstKeyframeAreDropped() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertTrue(depacketizer.needsKeyframe)
        XCTAssertNil(depacketizer.push(packet(1, trail, marker: true)))
        XCTAssertTrue(depacketizer.needsKeyframe)
    }

    /// The Mac doesn't retransmit: a gap loses the picture, and every one after it until
    /// a keyframe, since they predict from what was lost.
    func test_aLostPacketDropsPicturesUntilTheNextKeyframe() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertNotNil(depacketizer.push(packet(1, idr, marker: true)))
        let parts = fragments(idr, sizes: [5, 5])
        XCTAssertNil(depacketizer.push(packet(2, parts[0], timestamp: 1700)))
        XCTAssertNil(depacketizer.push(packet(4, trail, marker: true, timestamp: 2500)), "packet 3 never came")
        XCTAssertTrue(depacketizer.needsKeyframe)
        XCTAssertNil(depacketizer.push(packet(5, trail, marker: true, timestamp: 3300)))
        XCTAssertEqual(depacketizer.push(packet(6, idr, marker: true, timestamp: 4100))?.nalUnits, [idr])
        XCTAssertFalse(depacketizer.needsKeyframe)
    }

    /// Each offer starts the Mac on a new SSRC, at an IDR.
    func test_aNewStreamStartsOverAtItsKeyframe() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertNotNil(depacketizer.push(packet(1, idr, marker: true)))
        XCTAssertNil(depacketizer.push(packet(900, trail, marker: true, ssrc: 6)))
        XCTAssertNotNil(depacketizer.push(packet(901, idr, marker: true, ssrc: 6)))
    }

    /// After lost packets every picture handed on is still there to predict from, so the
    /// stream goes on at the Mac's refresh picture; after a picture was given up it isn't.
    func test_aStreamGoesOnFromARefreshPictureAfterALossButNotAfterAResync() {
        var depacketizer = RFBAppleHEVCDepacketizer()
        XCTAssertFalse(depacketizer.resumesAtRefresh)
        XCTAssertNotNil(depacketizer.push(packet(1, idr, marker: true)))
        XCTAssertNil(depacketizer.push(packet(3, trail, marker: true, timestamp: 1700)), "2 was lost")
        XCTAssertTrue(depacketizer.resumesAtRefresh)
        XCTAssertNil(depacketizer.push(packet(4, trail, marker: true, timestamp: 2500)))
        XCTAssertEqual(depacketizer.push(packet(5, trail, marker: true, timestamp: 3300, refresh: true))?.nalUnits, [trail])
        XCTAssertFalse(depacketizer.needsKeyframe)
        XCTAssertFalse(depacketizer.resumesAtRefresh)

        // A refresh picture that lost a packet of its own is no start, but one is still owed.
        XCTAssertNil(depacketizer.push(packet(7, trail, marker: true, timestamp: 4100, refresh: true)))
        XCTAssertTrue(depacketizer.resumesAtRefresh)

        // A picture given up leaves a refresh nothing to predict from.
        depacketizer.resync()
        XCTAssertFalse(depacketizer.resumesAtRefresh)
        XCTAssertNil(depacketizer.push(packet(8, trail, marker: true, timestamp: 4900, refresh: true)))
        XCTAssertNotNil(depacketizer.push(packet(9, idr, marker: true, timestamp: 5700)))
    }
}
