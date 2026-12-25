import Foundation
import XCTest
@testable import KVMCore

final class RFBAppleMediaSessionTests: XCTestCase {
    private let offers = RFBAppleMediaOffers()
    private let epoch = ContinuousClock.now
    private let macSSRC: UInt32 = 0x0bad_cafe

    private func at(_ ms: Int) -> ContinuousClock.Instant { epoch + .milliseconds(ms) }

    /// An RTP packet protected as the Mac protects them, under the offer's server-to-viewer key.
    private func packet(_ sequence: UInt16, _ payload: Data, marker: Bool = true, timestamp: UInt32 = 900, refresh: Bool = false) throws -> Data {
        let keys = try RFBAppleSRTPKeys(masterKey: offers.videoKeys.serverToViewer, base: 0)
        var header = Data([0x90, (marker ? 0x80 : 0) | 100, UInt8(sequence >> 8), UInt8(sequence & 0xff)])
        header += RFBAppleRTCP.bigEndian(timestamp) + RFBAppleRTCP.bigEndian(macSSRC)
        header += Data([0x93, refresh ? 0x31 : 0x11, 0, 1, 0, 1, 0, 0])
        let body = header + (try keys.crypt(payload, ssrc: macSSRC, index: UInt64(sequence)))
        return body + keys.tag(body, Data(count: 4))
    }

    /// A report this side protected, in the clear: SRTCP encrypts all after its first 8 bytes.
    private func opened(_ datagram: Data) throws -> Data {
        let keys = try RFBAppleSRTPKeys(masterKey: offers.videoKeys.viewerToServer, base: 3)
        let trailer = datagram.count - 14
        let index = datagram[trailer..<trailer + 4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } & 0x7fff_ffff
        return datagram.prefix(8) + (try keys.crypt(datagram.subdata(in: 8..<trailer), ssrc: offers.videoSSRC, index: index))
    }

    private let idr = Data([0x26, 0x01, 0xee])
    private let trail = Data([0x02, 0x01, 0x77])

    /// Receiver reports keep both legs of the stream alive: about once a second each.
    func test_receiverReportsGoOutOnBothLegsOnceASecond() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        let first = session.due(at: at(0))
        XCTAssertEqual(first.map(\.leg), [.audio, .video])
        XCTAssertEqual(first.map { $0.datagram[1] }, [201, 201])
        XCTAssertEqual(first[0].datagram[4..<8], RFBAppleRTCP.bigEndian(offers.audioSSRC), "from the audio offer's SSRC")
        XCTAssertEqual(first[1].datagram[4..<8], RFBAppleRTCP.bigEndian(offers.videoSSRC))
        XCTAssertTrue(session.due(at: at(500)).isEmpty)
        XCTAssertEqual(session.due(at: at(1000)).count, 2)
    }

    /// A stream that starts behind its keyframe asks for one, again every half second until
    /// it comes, since the Mac drops a request it thinks too soon.
    func test_aMissingKeyframeIsAskedForUntilItComes() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        _ = session.due(at: at(0))
        XCTAssertNil(session.received(video: try packet(1, trail), at: at(10)))
        let request = session.due(at: at(50)).filter { $0.datagram[1] == 206 }
        XCTAssertEqual(request.map(\.leg), [.video])
        XCTAssertEqual(try opened(try XCTUnwrap(request.first).datagram)[8..<12], RFBAppleRTCP.bigEndian(macSSRC), "about the Mac's stream")
        XCTAssertFalse(session.due(at: at(300)).contains { $0.datagram[1] == 206 })
        XCTAssertTrue(session.due(at: at(550)).contains { $0.datagram[1] == 206 })

        XCTAssertEqual(session.received(video: try packet(2, idr, timestamp: 1700), at: at(560))?.nalUnits, [idr])
        XCTAssertFalse(session.due(at: at(1100)).contains { $0.datagram[1] == 206 })
    }

    /// A picture that fails to decode leaves nothing to predict from: pictures stop until a
    /// keyframe, which is asked for.
    func test_aPictureThatFailedToDecodeWaitsForAKeyframe() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        XCTAssertNotNil(session.received(video: try packet(1, idr), at: at(0)))
        session.pictureFailed()
        XCTAssertNil(session.received(video: try packet(2, trail, timestamp: 1700), at: at(30)))
        XCTAssertTrue(session.due(at: at(40)).contains { $0.datagram[1] == 206 })
        XCTAssertNotNil(session.received(video: try packet(3, idr, timestamp: 2500), at: at(60)))
    }

    /// Rate reports go out on the picture's leg once pictures arrive, every tick.
    func test_rateReportsFollowThePictures() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        XCTAssertFalse(session.due(at: at(0)).contains { $0.datagram[1] == 204 })
        _ = session.received(video: try packet(1, idr), at: at(10))
        let report = session.due(at: at(50)).filter { $0.datagram[1] == 204 }
        XCTAssertEqual(report.map(\.leg), [.video])
        XCTAssertEqual(try opened(try XCTUnwrap(report.first).datagram)[8..<12], Data("RCTL".utf8))
    }

    func test_forgeriesAndTheMacsReportsAreNotPictures() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        var forged = try packet(1, idr)
        forged[13] ^= 1
        XCTAssertNil(session.received(video: forged, at: at(0)))
        XCTAssertNil(session.received(video: Data([0x80, 200, 0, 6]) + Data(count: 24), at: at(0)))
    }

    /// Lost packets ask for a refresh, a picture predicted from one acknowledged, which is a
    /// fraction of a keyframe's size; the Mac takes its own size in place of the one named.
    func test_aLossAsksForARefreshAndTheRefreshPictureGoesOn() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        session.offered(width: 1600, height: 1000, at: at(0))
        XCTAssertNotNil(session.received(video: try packet(1, idr), at: at(0)))
        _ = session.due(at: at(0))
        XCTAssertNil(session.received(video: try packet(3, trail, timestamp: 1700), at: at(30)))
        let request = try XCTUnwrap(session.due(at: at(50)).first { $0.datagram[1] == 206 })
        let opened = try opened(request.datagram)
        XCTAssertEqual(opened[0], 0x82, "format 2")
        XCTAssertEqual(opened[8..<16], RFBAppleRTCP.bigEndian(macSSRC) + Data([0x06, 0x40, 0x03, 0xe8]))
        XCTAssertNotNil(session.received(video: try packet(4, trail, timestamp: 2500, refresh: true), at: at(60)))
        XCTAssertFalse(session.due(at: at(600)).contains { $0.datagram[1] == 206 })
    }

    /// Each picture decoded is acknowledged by its timestamp, alone in its datagram, so the
    /// Mac keeps it to predict a refresh from.
    func test_aDecodedPictureIsAcknowledged() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        let picture = try XCTUnwrap(session.received(video: try packet(1, idr, timestamp: 200_800), at: at(0)))
        let ack = try opened(session.acknowledgement(of: picture))
        XCTAssertEqual(ack, Data([0x80, 204, 0, 3]) + RFBAppleRTCP.bigEndian(offers.videoSSRC) + Data([0, 0, 0, 5]) + RFBAppleRTCP.bigEndian(200_800))
    }

    /// The Mac reports on the picture's leg every second, pictures or not: a leg quiet for
    /// longer than a few of those has lost its stream, to a firewall or a dropped path.
    func test_aStreamFallsSilentWhenNothingArrives() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        session.offered(width: 1600, height: 1000, at: at(0))
        XCTAssertFalse(session.isSilent(at: at(9_000)))
        XCTAssertTrue(session.isSilent(at: at(10_000)), "nothing since the offer")
        _ = session.received(video: Data([0x80, 200, 0, 6]) + Data(count: 24), at: at(10_500))
        XCTAssertFalse(session.isSilent(at: at(15_000)), "the Mac's report counts")
        XCTAssertTrue(session.isSilent(at: at(20_500)))
    }

    /// Packets arriving and no picture coming of them for seconds: the link loses more than
    /// a refresh or keyframe can mend.
    func test_aStreamThatNeverGetsAPictureThroughIsOverwhelmed() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        session.offered(width: 1600, height: 1000, at: at(0))
        XCTAssertNotNil(session.received(video: try packet(1, idr), at: at(100)))
        var sequence: UInt16 = 3 // 2 was lost
        for ms in stride(from: 200, through: 4_000, by: 100) {
            _ = session.received(video: try packet(sequence, trail, timestamp: UInt32(ms * 24)), at: at(ms))
            sequence += 2
        }
        XCTAssertNil(session.overwhelmed(at: at(4_000)))
        for ms in stride(from: 4_100, through: 4_300, by: 100) {
            _ = session.received(video: try packet(sequence, trail, timestamp: UInt32(ms * 24)), at: at(ms))
            sequence += 2
        }
        XCTAssertNotNil(session.overwhelmed(at: at(4_300)))
    }

    /// A still screen sends nothing, which says nothing about the link.
    func test_aStillScreenIsNotOverwhelmed() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        session.offered(width: 1600, height: 1000, at: at(0))
        XCTAssertNotNil(session.received(video: try packet(1, idr), at: at(100)))
        XCTAssertNil(session.overwhelmed(at: at(60_000)))
    }

    /// Pictures arriving later and later: a queue building on the way, which the Mac's
    /// rate floor of 20 Mbit/s can't come down under.
    func test_aGrowingQueueIsOverwhelmed() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        session.offered(width: 1600, height: 1000, at: at(0))
        var sequence: UInt16 = 1
        func picture(_ n: Int, queued: Int) throws {
            _ = session.received(video: try packet(sequence, n == 0 ? idr : trail, timestamp: UInt32(n * 800)), at: at(n * 100 / 3 + queued))
            sequence += 1
        }
        for n in 0..<300 { try picture(n, queued: 0) }
        XCTAssertNil(session.overwhelmed(at: at(10_000)))
        // 40 ms more queued each picture: past half a second within a second, then held there.
        var n = 300
        while n * 100 / 3 < 15_000 {
            try picture(n, queued: min(700, (n - 299) * 40))
            n += 1
        }
        XCTAssertNotNil(session.overwhelmed(at: at(15_000)))
    }


    /// A sound packet as the Mac sends one: AAC-ELD's payload type, no header extension,
    /// under the audio offer's server-to-viewer key.
    private func soundPacket(_ sequence: UInt16, _ unit: Data, payloadType: UInt8 = 101, key: Data? = nil) throws -> Data {
        let keys = try RFBAppleSRTPKeys(masterKey: key ?? offers.audioKeys.serverToViewer, base: 0)
        var header = Data([0x80, 0x80 | payloadType, UInt8(sequence >> 8), UInt8(sequence & 0xff)])
        header += RFBAppleRTCP.bigEndian(UInt32(sequence) * 480) + RFBAppleRTCP.bigEndian(0x50fe_cafe)
        let body = header + (try keys.crypt(unit, ssrc: 0x50fe_cafe, index: UInt64(sequence)))
        return body + keys.tag(body, Data(count: 4))
    }

    /// Each sound packet is one AAC-ELD unit, which comes out as it was sent.
    func test_soundPacketsComeOutAsTheirUnits() throws {
        let session = try RFBAppleMediaSession(offers: offers, epoch: epoch)
        let unit = Data([0x11, 0x22, 0x33, 0x44, 0x55])
        XCTAssertEqual(session.received(audio: try soundPacket(1, unit)), unit)
        XCTAssertNil(session.received(audio: try soundPacket(2, unit, payloadType: 100)), "not sound")
        XCTAssertNil(session.received(audio: try soundPacket(3, unit, key: offers.videoKeys.serverToViewer)), "not under the sound's key")
        XCTAssertNil(session.received(audio: try soundPacket(1, unit)), "already played")
    }

}
