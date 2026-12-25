import Foundation

/// Puts the Mac's HEVC pictures back together from RTP (RFC 7798: single units, aggregation
/// packets and fragmentation units; one tile, so no decoding order numbers). The Mac never
/// retransmits, so a lost packet loses its picture and every one after it, which predict
/// from it, until a keyframe or, where every earlier picture was handed on, the Mac's
/// refresh picture: `needsKeyframe` and `resumesAtRefresh` say which to ask for.
struct RFBAppleHEVCDepacketizer {
    struct Picture: Equatable {
        let nalUnits: [Data]
        let timestamp: UInt32
        let isKeyframe: Bool
    }

    private(set) var needsKeyframe = true
    /// Out of step by lost packets alone, with every picture before them handed on.
    private var resumable = false
    var resumesAtRefresh: Bool { needsKeyframe && resumable }
    private var ssrc: UInt32?
    private var sequence: UInt16 = 0
    private var units: [Data] = []
    private var fragment: Data?
    private var broken = false

    mutating func push(_ packet: RFBAppleRTP) -> Picture? {
        if packet.ssrc != ssrc {
            self = Self()
            ssrc = packet.ssrc
        } else if packet.sequence != sequence &+ 1 {
            lose()
        }
        sequence = packet.sequence
        if !broken { take(packet.payload) }
        guard packet.marker else { return nil }

        defer {
            units = []
            fragment = nil
            broken = false
        }
        guard !broken, fragment == nil, !units.isEmpty else {
            lose()
            return nil
        }
        // IRAP pictures, 16...21: an IDR, CRA or BLA starts afresh.
        let isKeyframe = units.contains { (16...21).contains(($0[0] >> 1) & 0x3f) }
        if needsKeyframe && !isKeyframe && !(packet.refresh && resumable) { return nil }
        needsKeyframe = false
        resumable = false
        return Picture(nalUnits: units, timestamp: packet.timestamp, isKeyframe: isKeyframe)
    }

    /// A picture handed on could not be kept, so a refresh has nothing to predict from.
    mutating func resync() {
        needsKeyframe = true
        resumable = false
    }

    private mutating func lose() {
        resumable = resumable || !needsKeyframe
        broken = true
        needsKeyframe = true
    }

    private mutating func take(_ payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count > 2 else { return lose() }
        switch (bytes[0] >> 1) & 0x3f {
        case 48: // Aggregation packet: 16-bit sizes, each followed by its unit.
            var at = 2
            while at + 2 <= bytes.count {
                let size = Int(bytes[at]) << 8 | Int(bytes[at + 1])
                at += 2
                guard size > 0, at + size <= bytes.count else { return lose() }
                units.append(Data(bytes[at..<at + size]))
                at += size
            }
        case 49: // Fragmentation unit: the unit's header is the payload header's with the FU's type.
            let header = bytes[2], start = header & 0x80 != 0, end = header & 0x40 != 0
            if start {
                guard fragment == nil else { return lose() }
                fragment = Data([bytes[0] & 0x81 | (header & 0x3f) << 1, bytes[1]])
            }
            guard fragment != nil else { return lose() }
            fragment?.append(contentsOf: bytes[3...])
            if end, let whole = fragment {
                units.append(whole)
                fragment = nil
            }
        case 50: // PACI: not sent by the Mac.
            lose()
        default:
            units.append(payload)
        }
    }
}
