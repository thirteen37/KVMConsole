import CoreGraphics
import Foundation
import Security
import zlib

/// High Performance's media stream, negotiated over RFB: the viewer offers AVConference
/// streams in message `0x1c`, and the Mac sends the screen as HEVC and its sound as AAC-ELD,
/// SRTP over UDP. The Mac answers in rectangles of encoding 1010.
///
/// Ported from zDesk (MIT, © 2026 Andrew Chen), `src/vnc_apple_media.rs`, which rebuilt
/// Apple's offers field by field from captures and measured every rule here against macOS
/// 26.6 (`docs/apple-vnc-889.md`, "The media stream").
enum RFBAppleMedia {
    /// The virtual display for a window of `window` points on a screen of `scale` (1 or 2):
    /// whole even points, no smaller than the 800×600 Apple's viewer allows, and scaled down
    /// to fit the 3840×2160 pixels the display's modes reach.
    ///
    /// An `enlargement` over 1 is for a screen too small for a desktop: the display is that
    /// many times the window, or more where the least size asks it, always in the window's
    /// shape. It gives up density, not points, where both don't fit: an iPhone held upright.
    static func virtualDisplaySize(
        window: CGSize, scale: CGFloat, enlargement: CGFloat = 1
    ) -> (pixels: (width: Int, height: Int), points: (width: Int, height: Int)) {
        var window = window
        var density = scale >= 2 ? 2 : 1
        if enlargement > 1 {
            let growth = max(enlargement, 800 / window.width, 600 / window.height)
            window = CGSize(width: window.width * growth, height: window.height * growth)
            if window.width * 2 > 3840 || window.height * 2 > 2160 { density = 1 }
        }
        let fit = min(1, 3840 / (window.width * CGFloat(density)), 2160 / (window.height * CGFloat(density)))
        func even(_ value: CGFloat, least: Int) -> Int { max(least, Int(value * fit / 2) * 2) }
        let points = (width: even(window.width, least: 800), height: even(window.height, least: 600))
        return ((points.width * density, points.height * density), points)
    }

    /// `0x1c` flags: bit 0 60 fps, bit 2 the pointer left out of the picture (it still
    /// comes as its own shape over RFB). Big-endian, unlike a published description.
    static let flags: UInt32 = 0x5
    /// `avcMediaStreamNegotiatorMode` of each offer.
    static let audioMode = 8
    static let videoMode = 7
    /// Pictures a frame. Apple's viewer asks for 4 strips, each its own picture to stitch;
    /// one is the whole display.
    static let tilesPerFrame = 1

    struct KeyPair: Equatable, Sendable {
        /// SRTP master keys, 32 bytes of AES-256 key and 14 of salt.
        let viewerToServer: Data
        let serverToViewer: Data
    }

    enum Reply: Equatable {
        /// Message 1: the streams' ports on the Mac, which the viewer receives on too.
        case ports(audio: UInt16, video: UInt16)
        /// Message 2: AVConference accepted the offer.
        case answer
        /// Message 3: type 2 is an offer the Mac made nothing of; type 1 sub-code 1 another
        /// viewer holding the stream.
        case error(kind: UInt32, subCode: UInt32)
        case other(UInt16)
    }

    // MARK: The offers

    /// The viewer's model and builds, as Apple's client on macOS 26.6 (25G83) reported them.
    private static let remoteEndpointInfo = Data([0x08, 0x00, 0x10, 0x01, 0x1a, 0x0d]) + Data("VirtualMac2,1".utf8)
        + Data([0x22, 0x08]) + Data("2215.5.1".utf8) + Data([0x2a, 0x05]) + Data("25G83".utf8)

    /// The blob's `f9` entries `(f1, f2, f3)`: audio codecs and, with `f1 = 0`, bitrates.
    private static let codecEntries: [(UInt64, UInt64, UInt64?)] = [
        (1, 299, nil),
        (4074, 0, 16_384),
        (0, 75_000_000, 524_288),
        (0, 20_000_000, 98_304),
        (0, 40_000_000, 12_288),
        (0, 60_000_000, 262_144),
        (16, 4100, nil),
        (0, 100_000_000, 1_048_576),
        (4, 6500, nil),
        (0, 6_000_000, 131_072),
    ]

    static func audioOfferBlob(ssrc: UInt32) -> Data {
        var blob = Protobuf()
        blob.uint(1, 1)
        blob.uint(2, 1)
        var stream = Protobuf()
        stream.uint(1, UInt64(ssrc))
        stream.uint(2, 0)
        stream.uint(3, 0)
        // The RTP payload types taken, a bit each; `0x1000` is AAC-ELD's 101.
        stream.uint(4, 24_191)
        stream.uint(5, 0)
        stream.uint(6, 0)
        blob.message(3, stream)
        blob.tail(codecEntries, f13: 17_169_649_764_059_066_368)
        return blob.data
    }

    /// H.264 (payload 123) and HEVC (100), as Apple's viewer offers them; the Mac sends HEVC.
    /// The display sizes the picture, not these fields.
    static func videoOfferBlob(ssrc: UInt32, width: Int, height: Int, tiles: Int) -> Data {
        func codec(_ id: UInt64, levels: [UInt64], features: String, f4: UInt64) -> Protobuf {
            var codec = Protobuf()
            codec.uint(1, id)
            for which in levels {
                var level = Protobuf()
                level.uint(1, 1)
                level.uint(2, which)
                level.uint(3, 50_115)
                level.uint(4, 0)
                codec.message(2, level)
            }
            codec.bytes(3, Data(features.utf8))
            codec.uint(4, f4)
            return codec
        }
        var blob = Protobuf()
        blob.uint(1, 1)
        blob.uint(2, 1)
        var stream = Protobuf()
        stream.uint(1, UInt64(ssrc))
        stream.uint(2, 0)
        stream.message(3, codec(123, levels: [1, 2, 1, 2], features: "FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:4/3,5/8;XR:4/3,5/8;", f4: 1))
        stream.message(3, codec(100, levels: [1, 2], features: "FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:4/3,5/8;XR:4/3,5/8;", f4: 14))
        stream.uint(4, UInt64(width))
        stream.uint(5, UInt64(height))
        stream.uint(6, UInt64(tiles))
        stream.uint(7, 1)
        stream.uint(8, 63)
        stream.uint(9, 1)
        stream.uint(12, 1)
        blob.message(5, stream)
        // The same entries, the 40 Mbit/s one first.
        var entries = codecEntries
        entries.insert(entries.remove(at: 4), at: 0)
        blob.tail(entries, f13: 17_169_649_764_516_085_760)
        return blob.data
    }

    /// One AVConference offer: a binary plist around the zlib-deflated blob.
    static func offer(mode: Int, blob: Data, callID: String) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: [
                "avcMediaStreamOptionRemoteEndpointInfo": remoteEndpointInfo,
                "avcMediaStreamNegotiatorMode": mode,
                "avcMediaStreamNegotiatorMediaBlob": try deflate(blob),
                "avcMediaStreamOptionCallID": callID,
            ] as [String: Any],
            format: .binary,
            options: 0
        )
    }

    /// `RFBMediaStreamServerConfiguration`, version 3, for one display:
    ///
    ///     +0x00 u8 0x1c, pad, u16 body length
    ///     +0x04 u16 version 3, u32 flags
    ///     +0x0a u16 audio, video 1 and video 2 offer lengths, then u32 zero
    ///     +0x14 16-byte session UUID
    ///     +0x24 audio keys (viewer → server, server → viewer), the audio offer,
    ///           then video 1's keys and offer
    static func configurationMessage(
        sessionUUID: Data, audioOffer: Data, audioKeys: KeyPair, videoOffer: Data, videoKeys: KeyPair
    ) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(0x1c)
        writer.writePadding(count: 1)
        let body = 0x7c + audioOffer.count + 92 + videoOffer.count
        writer.writeUInt16(UInt16(body))
        writer.writeUInt16(3)
        writer.writeUInt32(flags)
        writer.writeUInt16(UInt16(audioOffer.count))
        writer.writeUInt16(UInt16(videoOffer.count))
        writer.writeUInt16(0)
        writer.writeUInt32(0)
        writer.writeData(sessionUUID)
        for part in [audioKeys.viewerToServer, audioKeys.serverToViewer, audioOffer,
                     videoKeys.viewerToServer, videoKeys.serverToViewer, videoOffer] {
            writer.writeData(part)
        }
        return writer.data
    }

    /// The body of an encoding-1010 rectangle, after its u16 size.
    static func parseReply(_ body: Data) throws -> Reply {
        let bytes = [UInt8](body)
        guard bytes.count >= 8 else {
            throw RFBError.malformedMessage("media-stream reply of \(bytes.count) bytes")
        }
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]) }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) << 16 | UInt32(u16(at + 2)) }
        switch u16(0) {
        case 1:
            guard bytes.count >= 36 else {
                throw RFBError.malformedMessage("media-stream ports of \(bytes.count) bytes")
            }
            guard u32(10) & u32(16) & 1 != 0 else {
                throw RFBError.malformedMessage("the Mac enabled no audio or video stream")
            }
            return .ports(audio: u16(8), video: u16(14))
        case 2:
            guard bytes.count >= 18,
                  bytes.count == 18 + Int(u16(8)) + Int(u16(10)) + Int(u16(12)) else {
                throw RFBError.malformedMessage("media-stream answer of \(bytes.count) bytes")
            }
            return .answer
        case 3:
            guard bytes.count >= 16 else {
                throw RFBError.malformedMessage("media-stream error of \(bytes.count) bytes")
            }
            return .error(kind: u32(8), subCode: u32(12))
        case let other:
            return .other(other)
        }
    }

    /// A zlib stream (header and checksum), as the Mac inflates it.
    private static func deflate(_ data: Data) throws -> Data {
        var length = compressBound(uLong(data.count))
        var output = Data(count: Int(length))
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compress(
                    out.baseAddress?.assumingMemoryBound(to: Bytef.self), &length,
                    input.baseAddress?.assumingMemoryBound(to: Bytef.self), uLong(data.count)
                )
            }
        }
        guard status == Z_OK else { throw RFBError.malformedMessage("zlib compress failed: \(status)") }
        return output.prefix(Int(length))
    }

    /// Varints and length-delimited fields: all the offers use.
    private struct Protobuf {
        var data = Data()

        mutating func varint(_ value: UInt64) {
            var value = value
            while value >= 0x80 {
                data.append(UInt8(truncatingIfNeeded: value) | 0x80)
                value >>= 7
            }
            data.append(UInt8(value))
        }

        mutating func uint(_ field: UInt64, _ value: UInt64) {
            varint(field << 3)
            varint(value)
        }

        mutating func bytes(_ field: UInt64, _ value: Data) {
            varint(field << 3 | 2)
            varint(UInt64(value.count))
            data += value
        }

        mutating func message(_ field: UInt64, _ inner: Protobuf) {
            bytes(field, inner.data)
        }

        /// Every blob ends with the library's name, `f8`, the codec entries, `f13`, `f14`, `f16`.
        mutating func tail(_ entries: [(UInt64, UInt64, UInt64?)], f13: UInt64) {
            bytes(6, Data("Viceroy 1.7.0".utf8))
            uint(8, 0)
            for (f1, f2, f3) in entries {
                var entry = Protobuf()
                entry.uint(1, f1)
                entry.uint(2, f2)
                if let f3 { entry.uint(3, f3) }
                message(9, entry)
            }
            uint(13, f13)
            uint(14, 2)
            uint(16, 0)
        }
    }
}

/// One session's negotiation identity. The Mac starts a fresh stream on each offer, under
/// the same keys, so they last the session.
struct RFBAppleMediaOffers: Sendable {
    let sessionUUID = UUID()
    let audioKeys = RFBAppleMediaOffers.keyPair()
    let videoKeys = RFBAppleMediaOffers.keyPair()
    let audioSSRC = UInt32.random(in: .min ... .max)
    let videoSSRC = UInt32.random(in: .min ... .max)

    /// The `0x1c` message for a display of this many backing pixels.
    func configuration(width: Int, height: Int) throws -> Data {
        let callID = sessionUUID.uuidString
        let uuid = withUnsafeBytes(of: sessionUUID.uuid) { Data($0) }
        return RFBAppleMedia.configurationMessage(
            sessionUUID: uuid,
            audioOffer: try RFBAppleMedia.offer(mode: RFBAppleMedia.audioMode, blob: RFBAppleMedia.audioOfferBlob(ssrc: audioSSRC), callID: callID),
            audioKeys: audioKeys,
            videoOffer: try RFBAppleMedia.offer(
                mode: RFBAppleMedia.videoMode,
                blob: RFBAppleMedia.videoOfferBlob(ssrc: videoSSRC, width: width, height: height, tiles: RFBAppleMedia.tilesPerFrame),
                callID: callID
            ),
            videoKeys: videoKeys
        )
    }

    private static func keyPair() -> RFBAppleMedia.KeyPair {
        RFBAppleMedia.KeyPair(viewerToServer: randomKey(), serverToViewer: randomKey())
    }

    private static func randomKey() -> Data {
        var key = Data(count: 46)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 46, $0.baseAddress!) }
        precondition(status == errSecSuccess, "the system's random source failed")
        return key
    }
}
