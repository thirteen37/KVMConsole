import Foundation
import XCTest
@testable import KVMCore

/// Vectors from zDesk (MIT), made by an independent Python SRTP that decrypted and
/// authenticated the Mac's own packets, and a rate report the Mac accepted.
final class RFBAppleSRTPTests: XCTestCase {
    private let master = Data(0..<46)

    func test_unprotectsWhatAnIndependentImplementationProtected() throws {
        let packet = Data(hex: "80e412340a0b0c0dcafebabe610005049285d9955b8928769900c5323d679c04bbccbf")
        let receiver = try RFBAppleSRTPReceiver(masterKey: master)
        let rtp = try XCTUnwrap(receiver.unprotect(packet))
        XCTAssertEqual(rtp.payloadType, 100)
        XCTAssertTrue(rtp.marker)
        XCTAssertEqual(rtp.sequence, 0x1234)
        XCTAssertEqual(rtp.timestamp, 0x0a0b_0c0d)
        XCTAssertEqual(rtp.ssrc, 0xcafe_babe)
        XCTAssertEqual(rtp.payload, Data([0x02, 0x01]) + Data("hello, hevc".utf8))
        XCTAssertNil(receiver.unprotect(packet), "a duplicate is dropped")
    }

    func test_refusesAForgedPacketOrAnotherKeys() throws {
        var forged = Data(hex: "80e412340a0b0c0dcafebabe610005049285d9955b8928769900c5323d679c04bbccbf")
        XCTAssertNil(try RFBAppleSRTPReceiver(masterKey: Data(repeating: 7, count: 46)).unprotect(forged))
        forged[14] ^= 1
        XCTAssertNil(try RFBAppleSRTPReceiver(masterKey: master).unprotect(forged))
    }

    func test_protectsReportsAsAnIndependentImplementationDoes() throws {
        let sender = try RFBAppleSRTCPSender(masterKey: master)
        XCTAssertEqual(
            sender.protect(RFBAppleRTCP.pictureLossIndication(from: 0x0102_0304, about: 0xcafe_babe)),
            Data(hex: "81ce00020102030456a0870b8000000085553297faec4eb2d978")
        )
        XCTAssertEqual(
            sender.protect(RFBAppleRTCP.receiverReport(from: 0x0102_0304)),
            Data(hex: "80c900010102030480000001bcb6f8d4262f3495b496"),
            "the index counts up"
        )
    }

    /// The packets a probe sent, which the Mac's encoder answered with a refresh picture.
    func test_theRefreshRequestAndTheAcknowledgementAreAVConferences() {
        XCTAssertEqual(
            RFBAppleRTCP.refreshRequest(from: 0xb54e_0c1c, about: 0x39b8_5839, width: 1600, height: 1000),
            Data(hex: "82ce0003b54e0c1c39b85839064003e8")
        )
        XCTAssertEqual(
            RFBAppleRTCP.acknowledgement(from: 0x1203_c98d, picture: 200_800),
            Data(hex: "80cc00031203c98d0000000500031060")
        )
    }

    /// The Mac's extension word is 0x9301 or 0x9311, and 0x9331 on a refresh picture.
    func test_aRefreshPictureIsMarkedInTheHeaderExtension() throws {
        let keys = try RFBAppleSRTPKeys(masterKey: master, base: 0)
        func refresh(_ profile: UInt16) throws -> Bool? {
            var body = Data([0x90, 0xe4, 0, 1, 0, 0, 0, 0, 0, 0, 0, 9, UInt8(profile >> 8), UInt8(profile & 0xff), 0, 1, 0, 1, 0xd5, 0x2f])
            body += try keys.crypt(Data([0x02, 0x01, 0x77]), ssrc: 9, index: 1)
            return try RFBAppleSRTPReceiver(masterKey: master).unprotect(body + keys.tag(body, Data(count: 4)))?.refresh
        }
        XCTAssertEqual(try refresh(0x9301), false)
        XCTAssertEqual(try refresh(0x9311), false)
        XCTAssertEqual(try refresh(0x9331), true)
        XCTAssertEqual(try refresh(0x1020), false, "another extension's bits mean nothing")
    }

    /// Byte for byte a report the Mac took, 5.9 s into its stream with 2970 picture
    /// packets in: the echo of a timestamp >> 8, no hold, the clock, no delay, the count
    /// and the bandwidth.
    func test_aRateReportIsOneTheMacTook() {
        let epoch = ContinuousClock.now
        let at = epoch + .nanoseconds(5_908_203_200)
        var feedback = RFBAppleRateFeedback(epoch: epoch)
        XCTAssertNil(feedback.report(from: 0x0d96_7839, at: at), "nothing to echo yet")
        for _ in 0..<2970 {
            feedback.received(ssrc: 0x1234_5678, timestamp: 0x8042, at: at)
        }
        XCTAssertEqual(
            feedback.report(from: 0x0d96_7839, at: at),
            Data(hex: "80cc00070d9678395243544c85000004008000000000000017a200000b9aea60")
        )
    }

    /// A steady lag reads as no delay, a growing one as the queue, and it drains again.
    func test_theReportedDelayIsAQueueBuildingOnTheWay() {
        let epoch = ContinuousClock.now
        var feedback = RFBAppleRateFeedback(epoch: epoch)
        func picture(_ n: Int, queued: Int) {
            feedback.received(
                ssrc: 9,
                timestamp: 0xffff_f000 &+ UInt32(n * 800),
                at: epoch + .milliseconds(n * 100 / 3 + 5 + queued)
            )
        }
        for n in 0..<300 { picture(n, queued: 0) }
        XCTAssertLessThan(feedback.delay, 0.001)
        for n in 300..<330 { picture(n, queued: (n - 299) * 10) }
        XCTAssertTrue((0.2..<0.3).contains(feedback.delay), "\(feedback.delay)")
        for n in 330..<400 { picture(n, queued: 0) }
        XCTAssertLessThan(feedback.delay, 0.001)
    }
}

private extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}
