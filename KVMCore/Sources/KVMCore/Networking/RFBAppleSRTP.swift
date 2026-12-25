import CommonCrypto
import CryptoKit
import Foundation

/// The media stream's protection, RFC 3711: AES-256 counter mode with an HMAC-SHA1-80 tag,
/// keyed from the 46-byte masters this side put in the offer. Packets in use the Mac's
/// server-to-viewer key; this side's reports go out as SRTCP under viewer-to-server.
///
/// Ported from zDesk (MIT, © 2026 Andrew Chen), `src/vnc_apple_media.rs`.
struct RFBAppleRTP {
    let payloadType: UInt8
    let marker: Bool
    let sequence: UInt16
    let timestamp: UInt32
    let ssrc: UInt32
    /// The Mac's mark on a picture predicted only from one this side acknowledged: its
    /// answer to a refresh request.
    let refresh: Bool
    /// Decrypted, without the tag.
    let payload: Data
}

/// One direction's session keys (`key_derivation_rate` 0), from labels `base` (cipher),
/// `base + 1` (authentication) and `base + 2` (salt): 0 for SRTP, 3 for SRTCP.
struct RFBAppleSRTPKeys {
    static let tagLength = 10

    private let cipher: RFBAESCipher
    private let auth: SymmetricKey
    private let salt: [UInt8]

    init(masterKey: Data, base: UInt8) throws {
        guard masterKey.count == 46 else { throw RFBError.malformedMessage("SRTP master key of \(masterKey.count) bytes") }
        let master = try RFBAESCipher(operation: kCCEncrypt, key: masterKey.prefix(32), iv: nil)
        let masterSalt = [UInt8](masterKey.suffix(14))
        func derive(_ label: UInt8, _ count: Int) throws -> Data {
            var x = masterSalt
            x[7] ^= label
            return try Self.keystream(master, iv: x + [0, 0], count: count)
        }
        cipher = try RFBAESCipher(operation: kCCEncrypt, key: try derive(base, 32), iv: nil)
        auth = SymmetricKey(data: try derive(base + 1, 20))
        salt = [UInt8](try derive(base + 2, 14))
    }

    /// Encrypts or decrypts (the same XOR) a packet's protected bytes.
    func crypt(_ data: Data, ssrc: UInt32, index: UInt64) throws -> Data {
        var iv = salt + [0, 0]
        for byte in 0..<4 { iv[4 + byte] ^= UInt8(truncatingIfNeeded: ssrc >> (24 - 8 * byte)) }
        for byte in 0..<6 { iv[8 + byte] ^= UInt8(truncatingIfNeeded: index >> (40 - 8 * byte)) }
        let stream = try Self.keystream(cipher, iv: iv, count: data.count)
        // In place over raw bytes, which vectorizes; a zip over `Data` went byte by byte.
        var out = data
        out.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            stream.withUnsafeBytes { (stream: UnsafeRawBufferPointer) in
                for i in 0..<out.count { out[i] ^= stream[i] }
            }
        }
        return out
    }

    func tag(_ parts: Data...) -> Data {
        var hmac = HMAC<Insecure.SHA1>(key: auth)
        parts.forEach { hmac.update(data: $0) }
        return Data(hmac.finalize()).prefix(Self.tagLength)
    }

    /// Counter blocks from `iv`, its last two bytes counting, encrypted. A packet is far
    /// under the 1 MB those two bytes can count to.
    private static func keystream(_ cipher: RFBAESCipher, iv: [UInt8], count: Int) throws -> Data {
        let blocks = (count + 15) / 16
        precondition(blocks <= 0x10000, "an SRTP packet is under a megabyte")
        var counters = [UInt8]()
        counters.reserveCapacity(blocks * 16)
        for block in 0..<blocks {
            counters += iv.prefix(14)
            counters += [UInt8(block >> 8), UInt8(block & 0xff)]
        }
        return try cipher.process(Data(counters)).prefix(count)
    }
}

/// Opens one leg's packets: authenticated before anything is read, and dropped if no newer
/// than the last one from the same stream. One stream at a time: each offer starts the Mac
/// on a new SSRC, and the count starts over with it.
final class RFBAppleSRTPReceiver {
    private let keys: RFBAppleSRTPKeys
    private var last: (ssrc: UInt32, sequence: UInt16, rollover: UInt32)?

    init(masterKey: Data) throws {
        keys = try RFBAppleSRTPKeys(masterKey: masterKey, base: 0)
    }

    /// The packet in the clear, or nil for anything not an authentic, new RTP packet:
    /// RTCP, a forgery, a duplicate or a straggler.
    func unprotect(_ packet: Data) -> RFBAppleRTP? {
        let bytes = [UInt8](packet)
        guard bytes.count >= 12, bytes[0] >> 6 == 2, !(200...207).contains(bytes[1]) else { return nil }
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]) }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) << 16 | UInt32(u16(at + 2)) }
        var start = 12 + 4 * Int(bytes[0] & 0x0f)
        var refresh = false
        if bytes[0] & 0x10 != 0 {
            guard bytes.count >= start + 4 else { return nil }
            // Profile 0x9301, with bits 0x10 (to be acknowledged) and 0x20 (refresh) varying.
            let profile = u16(start)
            refresh = profile & ~0x30 == 0x9301 && profile & 0x20 != 0
            start += 4 + 4 * Int(u16(start + 2))
        }
        let end = bytes.count - RFBAppleSRTPKeys.tagLength
        guard end >= start else { return nil }

        let ssrc = u32(8), sequence = u16(2)
        let rollover = guessRollover(ssrc: ssrc, sequence: sequence)
        let rolloverBytes = withUnsafeBytes(of: rollover.bigEndian) { Data($0) }
        guard keys.tag(packet.prefix(end), rolloverBytes) == packet.suffix(RFBAppleSRTPKeys.tagLength) else { return nil }
        let index = UInt64(rollover) << 16 | UInt64(sequence)
        if let last, last.ssrc == ssrc, index <= UInt64(last.rollover) << 16 | UInt64(last.sequence) { return nil }
        guard let payload = try? keys.crypt(packet.subdata(in: start..<end), ssrc: ssrc, index: index) else { return nil }
        last = (ssrc, sequence, rollover)
        return RFBAppleRTP(
            payloadType: bytes[1] & 0x7f, marker: bytes[1] & 0x80 != 0,
            sequence: sequence, timestamp: u32(4), ssrc: ssrc, refresh: refresh, payload: payload
        )
    }

    /// RFC 3711 Appendix A: the rollover counter a sequence number most likely belongs to.
    private func guessRollover(ssrc: UInt32, sequence: UInt16) -> UInt32 {
        guard let last, last.ssrc == ssrc else { return 0 }
        if last.sequence < 0x8000 {
            return sequence &- last.sequence > 0x8000 && sequence > last.sequence ? last.rollover &- 1 : last.rollover
        }
        return sequence < last.sequence &- 0x8000 ? last.rollover &+ 1 : last.rollover
    }
}

/// Protects this side's reports (RFC 3711 §3.4): the header in the clear, the rest
/// encrypted under the packet's own 31-bit index, then `E || index` and the tag.
final class RFBAppleSRTCPSender {
    private let keys: RFBAppleSRTPKeys
    private var index: UInt32 = 0

    init(masterKey: Data) throws {
        keys = try RFBAppleSRTPKeys(masterKey: masterKey, base: 3)
    }

    func protect(_ report: Data) -> Data {
        let ssrc = report.dropFirst(4).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var packet = report.prefix(8)
        packet += (try? keys.crypt(report.dropFirst(8), ssrc: ssrc, index: UInt64(index))) ?? Data()
        packet += withUnsafeBytes(of: (0x8000_0000 | index).bigEndian) { Data($0) }
        packet += keys.tag(packet)
        index = (index + 1) & 0x7fff_ffff
        return packet
    }
}

/// The reports and requests the Mac takes. It reads a datagram only when its first
/// packet's sender SSRC is the one this side's offer named for the leg.
enum RFBAppleRTCP {
    /// With no report blocks. The Mac stops a stream that hears nothing back.
    static func receiverReport(from ssrc: UInt32) -> Data {
        Data([0x80, 201, 0, 1]) + bigEndian(ssrc)
    }

    /// RFC 4585's Picture Loss Indication: the Mac answers with an IDR, unless its last
    /// keyframe is under a second old.
    static func pictureLossIndication(from ssrc: UInt32, about mediaSSRC: UInt32) -> Data {
        Data([0x81, 206, 0, 2]) + bigEndian(ssrc) + bigEndian(mediaSSRC)
    }

    /// AVConference's request for a picture to go on from after a loss: format 2 with a
    /// size, which the Mac replaces with its own. It answers with a picture predicted from
    /// the last one acknowledged, or with an IDR, smaller than a PLI's, if it holds none.
    static func refreshRequest(from ssrc: UInt32, about mediaSSRC: UInt32, width: UInt16, height: UInt16) -> Data {
        Data([0x82, 206, 0, 3]) + bigEndian(ssrc) + bigEndian(mediaSSRC)
            + bigEndian(UInt32(width) << 16 | UInt32(height))
    }

    /// AVConference's acknowledgement of a whole picture, by its RTP timestamp: an APP
    /// packet named 5. The Mac's encoder keeps the newest acknowledged as a long-term
    /// reference to predict a refresh from. Alone in its datagram.
    static func acknowledgement(from ssrc: UInt32, picture timestamp: UInt32) -> Data {
        Data([0x80, 204, 0, 3]) + bigEndian(ssrc) + bigEndian(5) + bigEndian(timestamp)
    }

    static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

/// The `RCTL` rate report Apple's viewer sends every 50 ms on the picture's leg, alone in
/// its datagram. The Mac's rate controller moves its target between 20 and 60 Mbit/s by
/// the one-way delay alone: a queue building on the way.
struct RFBAppleRateFeedback {
    private let epoch: ContinuousClock.Instant
    private var ssrc: UInt32 = 0
    private var last: (timestamp: UInt32, at: ContinuousClock.Instant)?
    private var received: UInt32 = 0
    private var lag = OneWayDelay()

    init(epoch: ContinuousClock.Instant) {
        self.epoch = epoch
    }

    /// The one-way delay the next report carries, in seconds.
    var delay: Double { lag.delay }

    /// An authentic picture packet. A new SSRC is a new stream, and the report starts over.
    mutating func received(ssrc: UInt32, timestamp: UInt32, at: ContinuousClock.Instant) {
        if ssrc != self.ssrc {
            self = Self(epoch: epoch)
            self.ssrc = ssrc
        }
        last = (timestamp, at)
        received &+= 1
        lag.sample(timestamp: timestamp, at: at)
    }

    func report(from ssrc: UInt32, at now: ContinuousClock.Instant) -> Data? {
        guard let last else { return nil }
        func u16(_ value: some BinaryInteger) -> Data { Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
        let held = min(0xffff, max(0, Int((now - last.at) / .milliseconds(1))))
        let clock = UInt64((now - epoch).seconds * 1024)
        let delay = UInt16(min(Double(UInt16.max), lag.delay * 8192))
        var report = Data([0x80, 204, 0, 7])
        report += RFBAppleRTCP.bigEndian(ssrc)
        report += Data("RCTL".utf8)
        report += Data([0x85, 0, 0, 4])
        report += u16(last.timestamp >> 8)
        report += Data(count: 4)
        for field in [held, Int(clock & 0xffff), Int(delay), Int(received & 0xfff), 60_000] {
            report += u16(field)
        }
        return report
    }

    /// As Apple's receiver estimates it: each picture's lag is its arrival less its
    /// timestamp, both from the stream's first picture. A short average follows the lag,
    /// a long one settles on its floor, and the delay is how far the short stands above.
    private struct OneWayDelay {
        private static let clockRate = 24_000.0
        private var first: ContinuousClock.Instant?
        private var previous: UInt32 = 0
        private var ticks: UInt64 = 0
        private var short = 0.0
        private var long = 0.0
        private(set) var delay = 0.0

        mutating func sample(timestamp: UInt32, at: ContinuousClock.Instant) {
            guard let first else { return restart(timestamp: timestamp, at: at) }
            // A later packet of the same picture, or one out of order.
            let step = Int32(bitPattern: timestamp &- previous)
            guard step > 0 else { return }
            previous = timestamp
            ticks += UInt64(step)
            let lag = (at - first).seconds - Double(ticks) / Self.clockRate
            // Thirty seconds off is a clock that jumped, not a queue.
            if lag - short > 30 || long - lag > 30 { return restart(timestamp: timestamp, at: at) }
            long = 0.9999 * long + 0.0001 * lag
            short = 0.9 * short + 0.1 * lag
            delay = short - long
            if delay < 0 {
                long = short
                delay = 0
            }
        }

        private mutating func restart(timestamp: UInt32, at: ContinuousClock.Instant) {
            self = Self()
            first = at
            previous = timestamp
        }
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
