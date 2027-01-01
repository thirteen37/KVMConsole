import Foundation
import XCTest
@testable import KVMCore

/// Vectors from zDesk (MIT): Apple's own negotiator's blobs captured on macOS 26.6, and the
/// Mac's replies as measured.
final class RFBAppleMediaTests: XCTestCase {
    func test_theBlobsAreWhatApplesNegotiatorProduces() {
        XCTAssertEqual(
            RFBAppleMedia.audioOfferBlob(ssrc: 3_606_155_525),
            Data(hex: "080110011a120885a2c6b70d1000180020ffbc0128003000320d56696365726f7920312e372e3040004a05080110ab024a0908ea1f1000188080014a0b080010c0d1e123188080204a0b08001080dac409188080064a0a08001080b489131880604a0b080010808ece1c188080104a0508101084204a0b08001080c2d72f188080404a05080410e4324a0b080010809bee02188080086880e0f084deafb6a3ee017002800100")
        )
        XCTAssertEqual(
            RFBAppleMedia.videoOfferBlob(ssrc: 3_023_179_925, width: 1600, height: 1000, tiles: 4),
            Data(hex: "080110012af5010895a1c8a10b10001a7d087b120a0801100118c387032000120a0801100218c387032000120a0801100118c387032000120a0801100218c3870320001a47464c533b4d533a2d313b4c463a2d313b4c54523b43414241433b504f533a303b454f443a313b4854533a323b52523a333b41523a342f332c352f383b58523a342f332c352f383b20011a5c0864120a0801100118c387032000120a0801100218c3870320001a3e464c533b4c463a2d313b504f533a353b454f443a313b4854533a323b52523a333b504f53453a343b41523a342f332c352f383b58523a342f332c352f383b200e20c00c28e80730043801403f48016001320d56696365726f7920312e372e3040004a0a08001080b489131880604a05080110ab024a0908ea1f1000188080014a0b080010c0d1e123188080204a0b08001080dac409188080064a0b080010808ece1c188080104a0508101084204a0b08001080c2d72f188080404a05080410e4324a0b080010809bee0218808008688080e7dedfafb6a3ee017002800100")
        )
    }

    func test_anOfferIsAPlistAroundTheDeflatedBlob() throws {
        let blob = RFBAppleMedia.audioOfferBlob(ssrc: 1)
        let offer = try RFBAppleMedia.offer(mode: 8, blob: blob, callID: "910BCF8F-D1D7-4EB6-B728-E1FDB02DD3B6")
        XCTAssertEqual(offer.prefix(8), Data("bplist00".utf8))
        let dictionary = try XCTUnwrap(PropertyListSerialization.propertyList(from: offer, format: nil) as? [String: Any])
        XCTAssertEqual(dictionary["avcMediaStreamNegotiatorMode"] as? Int, 8)
        XCTAssertEqual(dictionary["avcMediaStreamOptionCallID"] as? String, "910BCF8F-D1D7-4EB6-B728-E1FDB02DD3B6")
        XCTAssertEqual((dictionary["avcMediaStreamOptionRemoteEndpointInfo"] as? Data)?.count, 36)
        let deflated = try XCTUnwrap(dictionary["avcMediaStreamNegotiatorMediaBlob"] as? Data)
        XCTAssertEqual(deflated.first, 0x78, "a zlib stream, header and all")
        XCTAssertEqual(try RFBZlibInflater().inflate(deflated), blob)
    }

    func test_theConfigurationMessageLaysOutAsMeasured() {
        let audio = RFBAppleMedia.KeyPair(viewerToServer: Data(repeating: 0xa1, count: 46), serverToViewer: Data(repeating: 0xa2, count: 46))
        let video = RFBAppleMedia.KeyPair(viewerToServer: Data(repeating: 0xb1, count: 46), serverToViewer: Data(repeating: 0xb2, count: 46))
        let message = [UInt8](RFBAppleMedia.configurationMessage(
            sessionUUID: Data(repeating: 0x11, count: 16),
            audioOffer: Data(repeating: 0xaa, count: 300),
            audioKeys: audio,
            videoOffer: Data(repeating: 0xbb, count: 400),
            videoKeys: video
        ))
        XCTAssertEqual(message[0], 0x1c)
        XCTAssertEqual(Int(message[2]) << 8 | Int(message[3]), message.count - 4)
        XCTAssertEqual(Array(message[4..<6]), [0, 3], "version")
        XCTAssertEqual(Array(message[6..<10]), [0, 0, 0, 5], "60 fps, and the pointer left out")
        XCTAssertEqual(Array(message[0x0a..<0x10]), [0x01, 0x2c, 0x01, 0x90, 0, 0], "offer lengths")
        XCTAssertEqual(Array(message[0x10..<0x14]), [0, 0, 0, 0])
        XCTAssertEqual(Array(message[0x14..<0x24]), [UInt8](repeating: 0x11, count: 16))
        XCTAssertEqual(Array(message[0x24..<0x80]), [UInt8](audio.viewerToServer + audio.serverToViewer))
        let videoKeys = 0x80 + 300
        XCTAssertEqual(Array(message[videoKeys..<videoKeys + 92]), [UInt8](video.viewerToServer + video.serverToViewer))
        XCTAssertEqual(message.count, videoKeys + 92 + 400)
    }

    func test_theRepliesParseAsMeasured() throws {
        let ports = Data(hex: "0001000100000000170c00000001170d0000000100000000000000000000000000000000")
        XCTAssertEqual(try RFBAppleMedia.parseReply(ports), .ports(audio: 5900, video: 5901))
        XCTAssertEqual(try RFBAppleMedia.parseReply(Data(hex: "000200020000000000020003000000000000aabbccddee")), .answer)
        XCTAssertEqual(try RFBAppleMedia.parseReply(Data(hex: "00030001000000000000000200000000")), .error(kind: 2, subCode: 0))
        XCTAssertEqual(try RFBAppleMedia.parseReply(Data([0, 9, 0, 1, 0, 0, 0, 0])), .other(9))
        XCTAssertThrowsError(try RFBAppleMedia.parseReply(Data([0, 1, 0, 1])))
        XCTAssertThrowsError(try RFBAppleMedia.parseReply(Data([0, 1, 0, 1, 0, 0, 0, 0, 0])))
        var disabledAudio = ports
        disabledAudio[13] = 0
        XCTAssertThrowsError(try RFBAppleMedia.parseReply(disabledAudio))
        XCTAssertThrowsError(try RFBAppleMedia.parseReply(Data(hex: "000200020000000000020003000000000000aabbccdd")))
    }

    /// Fresh keys, SSRCs and ids every session, in the sizes the message has room for.
    func test_aSessionsOffersCarryItsOwnRandomKeys() throws {
        let one = RFBAppleMediaOffers()
        let two = RFBAppleMediaOffers()
        XCTAssertEqual(one.audioKeys.viewerToServer.count, 46)
        XCTAssertEqual(one.videoKeys.serverToViewer.count, 46)
        XCTAssertNotEqual(one.videoKeys.serverToViewer, two.videoKeys.serverToViewer)
        XCTAssertNotEqual(one.audioKeys.serverToViewer, one.videoKeys.serverToViewer)
        let message = try one.configuration(width: 3840, height: 2160)
        XCTAssertEqual(message[0], 0x1c)
        XCTAssertEqual(message.subdata(in: 0x24..<0x52), one.audioKeys.viewerToServer)
    }

    func test_aVirtualDisplayConfigurationMatchesNativesFiveModeDescriptor() {
        let message = [UInt8](RFBClientMessage.appleSetDisplayConfiguration(
            pixels: (1600, 1000), points: (1600, 1000), dynamic: true
        ))
        let descriptor = 0x9c + 5 * 0x1c
        func be16(_ at: Int) -> Int { Int(message[at]) << 8 | Int(message[at + 1]) }
        func be32(_ at: Int) -> Int { be16(at) << 16 | be16(at + 2) }
        func f32(_ at: Int) -> Float { Float(bitPattern: UInt32(be32(at))) }
        func f64(_ at: Int) -> Double { Double(bitPattern: UInt64(be32(at)) << 32 | UInt64(be32(at + 4))) }

        XCTAssertEqual(message[0], 0x1d)
        XCTAssertEqual(be16(2), message.count - 4)
        XCTAssertEqual(message.count, 0x0c + descriptor)
        XCTAssertEqual(be16(4), 1, "version")
        XCTAssertEqual(be16(6), 1, "one display")
        XCTAssertEqual(be32(8), 0)

        let display = 0x0c
        XCTAssertEqual(be16(display), descriptor)
        XCTAssertEqual(
            String(decoding: message[display + 2..<display + 2 + 30], as: UTF8.self),
            "Screen Sharing Virtual Display"
        )
        XCTAssertEqual(message[display + 2 + 30], 0, "the name is zero-filled")
        XCTAssertEqual(be32(display + 0x7a), 1, "dynamic resolution")
        XCTAssertEqual(be32(display + 0x7e), 0, "display type")
        XCTAssertEqual(f32(display + 0x82), 369.45456, accuracy: 0.0001, "the largest mode at 264 dpi")
        XCTAssertEqual(f32(display + 0x86), 207.81818, accuracy: 0.0001)
        XCTAssertEqual(be32(display + 0x8a), 3840, "maximum width")
        XCTAssertEqual(be32(display + 0x8e), 2160, "maximum height")
        XCTAssertEqual(be16(display + 0x92), 0, "current mode")
        XCTAssertEqual(be16(display + 0x94), 0, "preferred mode")
        XCTAssertEqual(be32(display + 0x96), 7, "rotations")
        XCTAssertEqual(be16(display + 0x9a), 5, "mode count")

        let modes = [
            [1600, 1000, 1600, 1000],
            [2880, 1800, 1440, 900],
            [3840, 2160, 1920, 1080],
            [2880, 1620, 1440, 810],
            [2624, 1696, 1312, 848],
        ]
        for (index, expected) in modes.enumerated() {
            let mode = display + 0x9c + index * 0x1c
            XCTAssertEqual([be32(mode), be32(mode + 4), be32(mode + 8), be32(mode + 12)], expected, "mode \(index)")
            XCTAssertEqual(f64(mode + 16), 60, "refresh")
            XCTAssertEqual(be32(mode + 24), 0, "mode flags")
        }

        let opening = [UInt8](RFBClientMessage.appleSetDisplayConfiguration(
            pixels: (3840, 2160), points: (1920, 1080), dynamic: false
        ))
        XCTAssertEqual(opening[0x0c + 0x7a + 3], 0, "the opening configuration is not dynamic")
    }

    /// The virtual display follows the window, in whole even points at the screen's density.
    func test_theVirtualDisplayIsTheWindowsSizeAtItsDensity() {
        let size = RFBAppleMedia.virtualDisplaySize(window: CGSize(width: 1441.5, height: 901), scale: 2)
        XCTAssertEqual(size.points.width, 1440)
        XCTAssertEqual(size.points.height, 900)
        XCTAssertEqual(size.pixels.width, 2880)
        XCTAssertEqual(size.pixels.height, 1800)
        let plain = RFBAppleMedia.virtualDisplaySize(window: CGSize(width: 1280, height: 800), scale: 1)
        XCTAssertEqual(plain.pixels.width, 1280)
        XCTAssertEqual(plain.pixels.height, 800)
    }

    /// 800×600 points is the least Apple's viewer asks for, and 3840×2160 pixels the most the
    /// display makes: a larger window gets a display of its shape that fits.
    func test_theVirtualDisplayStaysBetweenAppleLimits() {
        let small = RFBAppleMedia.virtualDisplaySize(window: CGSize(width: 640, height: 400), scale: 2)
        XCTAssertEqual(small.points.width, 800)
        XCTAssertEqual(small.points.height, 600)
        let large = RFBAppleMedia.virtualDisplaySize(window: CGSize(width: 2560, height: 1416), scale: 2)
        XCTAssertLessThanOrEqual(large.pixels.width, 3840)
        XCTAssertLessThanOrEqual(large.pixels.height, 2160)
        XCTAssertEqual(large.points.width, 1920)
        XCTAssertEqual(large.points.height, 1062)
    }

    /// An iPhone gets a desktop of twice its size, in its own shape.
    func test_anEnlargedDisplayKeepsTheWindowsShape() {
        func size(_ width: CGFloat, _ height: CGFloat) -> [Int] {
            let size = RFBAppleMedia.virtualDisplaySize(
                window: CGSize(width: width, height: height), scale: 3, enlargement: 2
            )
            return [size.points.width, size.points.height, size.pixels.width, size.pixels.height]
        }
        XCTAssertEqual(size(874, 330), [1748, 660, 3496, 1320], "on its side, at full density")
        XCTAssertEqual(size(402, 780), [804, 1560, 804, 1560], "upright, 2× density is too tall")
        XCTAssertEqual(size(375, 600), [800, 1280, 800, 1280], "grown to the least width")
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
