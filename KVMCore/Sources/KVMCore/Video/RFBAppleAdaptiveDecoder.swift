import Foundation

// A Mac's Adaptive picture (encoding 0x3f3, RFB 3.889): 8×8 tiles, coarse first and
// refined later, against a framebuffer the decoder keeps, since tiles copy from it,
// come from a cache of refined tiles, and refine what the last full update left.
//
// Ported from zDesk's `frontend/wasm/apple-adaptive/src/decoder.rs`, Copyright (c)
// 2026 Andrew Chen, MIT License; the format is described in its
// docs/apple-vnc-889.md ("Apple's own framebuffer encodings"). Pixels here are our
// framebuffer's BGRA: 0xAARRGGBB as a little-endian UInt32.

public enum RFBAppleAdaptiveError: Error, Equatable {
    case short(kind: UInt8, length: Int)
    case kind(UInt8)
    case tables(Int)
    case noTables
    case bounds
    case offset(Int, length: Int)
    case overrun
    case mark(want: UInt32, got: UInt32)
    case coefficients
    case unrefinable
}

/// A stream read most significant bit first. Past its end it reads zeros.
struct RFBAppleAdaptiveBits {
    private let data: [UInt8]
    private var next: Int
    private var window: UInt64 = 0
    private var held: UInt32 = 0

    init(_ data: [UInt8], at: Int) {
        self.data = data
        self.next = at
    }

    /// The next `n` bits, at most 24.
    mutating func get(_ n: UInt32) -> UInt32 {
        while held < n {
            let byte = next < data.count ? data[next] : 0
            next += 1
            window = (window << 8 | UInt64(byte)) & 0xffff_ffff_ffff
            held += 8
        }
        held -= n
        return UInt32((window >> UInt64(held)) & ((1 << UInt64(n)) - 1))
    }

    mutating func bit() -> Bool { get(1) == 1 }

    /// Read further past the body than Apple's viewer allows.
    var past: Bool { next > data.count + 500 }
}

public final class RFBAppleAdaptiveDecoder {
    typealias Bits = RFBAppleAdaptiveBits
    typealias Failure = RFBAppleAdaptiveError

    static let opaque: UInt32 = 0xff00_0000
    static let white: UInt32 = 0xffff_ffff
    static let black: UInt32 = opaque
    /// What a two-colour tile reusing its colours draws before any were read.
    static let firstPair: (UInt32, UInt32) = (white, 0xfffe_d5b5)

    private static let mark: UInt32 = 0x6d
    private static let partialMarks: [UInt32] = [0x6d, 0x76, 0x73]
    private static let cacheReadMax: UInt16 = 65_000
    private static let cacheWriteMax: UInt16 = 64_999
    private static let cachedY = 64, cachedCr = 15, cachedCb = 20
    private static let cachedLength = cachedY + cachedCr + cachedCb

    /// JPEG's zigzag order, with sixteen entries past the end for a run beyond it.
    static let natural: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
        13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
        52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63,
        63, 63, 63, 63, 63, 63,
    ]

    private(set) var width = 0
    private(set) var height = 0
    var pixels: [UInt32] = []
    private var tilesAcross = 0

    // What the viewer keeps for each tile: what the last full update that coded it
    // with coefficients left (for a partial update to refine), the full update that
    // last drew it, and where that update copied it from.
    private var precision: [UInt8] = []
    private var codedY: [Int8] = []
    private var codedCr: [Int8] = []
    private var codedCb: [Int8] = []
    private var hasChroma: [Bool] = []
    private var tileUpdate: [UInt32] = []
    private var copiedFrom: [Int] = []
    private var copiedAt: [Int] = []

    private var luminance: [Int32]?
    private var chrominance: [Int32] = []
    private let huffman = Huffman()
    private var updates: UInt32 = 0
    private var cache: [Int8] = []
    private var cached: UInt32 = 0
    private var written: UInt16 = 0
    private var drawn: UInt16 = 0

    public init() {}

    /// A black framebuffer of a new size with no tile coded. Tables and cache outlive it.
    public func resize(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt32](repeating: Self.black, count: width * height)
        tilesAcross = (width + 7) / 8
        let count = tilesAcross * ((height + 7) / 8)
        precision = [UInt8](repeating: 0, count: count)
        codedY = [Int8](repeating: 0, count: count * 64)
        codedCr = [Int8](repeating: 0, count: count)
        codedCb = [Int8](repeating: 0, count: count)
        hasChroma = [Bool](repeating: false, count: count)
        tileUpdate = [UInt32](repeating: 0, count: count)
        copiedFrom = [Int](repeating: -1, count: count)
        copiedAt = [Int](repeating: 0, count: count)
    }

    /// The rectangle's pixels as BGRA bytes, row after row.
    public func bgraBytes(x: Int, y: Int, width w: Int, height h: Int) -> Data {
        var data = Data(capacity: w * h * 4)
        pixels.withUnsafeBufferPointer { buffer in
            for row in y..<(y + h) {
                let start = row * width + x
                data.append(UnsafeBufferPointer(rebasing: buffer[start..<(start + w)]))
            }
        }
        return data
    }

    /// Decode one rectangle's body (after its u32 length). Returns whether it drew.
    @discardableResult
    public func decode(x: Int, y: Int, width w: Int, height h: Int, body: [UInt8]) throws -> Bool {
        guard let kind = body.first else { throw Failure.short(kind: 0, length: 0) }
        switch kind {
        case 2:
            guard body.count == 129 else { throw Failure.tables(body.count) }
            luminance = body[1...64].map { Int32($0) }
            chrominance = body[65...128].map { Int32($0) }
            return false
        case 0, 1:
            guard x < width, x + w <= width, y < height, y + h <= height else { throw Failure.bounds }
            let rect = Rect(x: x, y: y, w: w, h: h)
            if kind == 0 { try full(rect, body) } else { try partial(rect, body) }
            return true
        default:
            throw Failure.kind(kind)
        }
    }

    // MARK: Full update

    private func full(_ rect: Rect, _ body: [UInt8]) throws {
        guard body.count >= 6 else { throw Failure.short(kind: 0, length: body.count) }
        guard let luminance else { throw Failure.noTables }
        let tables = Tables(luminance: luminance, chrominance: chrominance)
        let precisions = (body[1], body[2])
        let offset = Int(body[3]) << 16 | Int(body[4]) << 8 | Int(body[5])
        guard offset <= body.count else { throw Failure.offset(offset, length: body.count) }
        var commands = Bits(body, at: 6)
        var data = Bits(body, at: offset)
        _ = commands.get(1)
        updates &+= 1

        var scan = Scan(rect: rect, across: tilesAcross)
        var single = Self.black
        var pair = Self.firstPair
        var previous = Block()
        var lastCoded: Int?
        var before = scan.at(width)
        var tile = [UInt32](repeating: 0, count: 64)
        while true {
            if commands.past { throw Failure.overrun }
            let command = commands.get(3)
            let covered = Self.tilesCovered(&commands)
            for _ in 0..<covered {
                let index = scan.index
                let here = scan.at(width)
                guard index < tileUpdate.count else { throw Failure.bounds }
                tileUpdate[index] = updates
                copiedFrom[index] = -1
                readTile(scan, into: &tile)
                switch command {
                case 0:
                    for i in 0..<64 { tile[i] = Self.white }
                case 1:
                    if index >= 1 {
                        copiedFrom[index] = index - 1
                        copiedAt[index] = before
                    }
                    copy(into: &tile, at: before)
                case 2:
                    let above = here - 8 * width
                    if index >= tilesAcross {
                        copiedFrom[index] = index - tilesAcross
                        copiedAt[index] = max(above, 0)
                    }
                    copy(into: &tile, at: above)
                case 3:
                    Self.masked(&data, &tile, set: Self.white, clear: Self.black)
                case 4:
                    let two = data.bit()
                    let reuse = data.bit()
                    if two {
                        if !reuse { pair = (Self.colour(&data), Self.colour(&data)) }
                        Self.masked(&data, &tile, set: pair.0, clear: pair.1)
                    } else {
                        if !reuse { single = Self.colour(&data) }
                        for i in 0..<64 { tile[i] = single }
                    }
                case 5:
                    let (block, saved) = try Self.expandBlock(&data, previous: previous, precisions: precisions, hasLast: lastCoded != nil)
                    switch saved {
                    case .coded(let p, let y, let cr, let cb):
                        precision[index] = p
                        codedY.replaceSubrange(index * 64..<index * 64 + 64, with: y)
                        codedCr[index] = cr
                        codedCb[index] = cb
                        hasChroma[index] = true
                    case .last:
                        if let last = lastCoded { copyRecord(from: last, to: index) }
                    case .nothing:
                        break
                    }
                    previous = block
                    lastCoded = index
                    Self.inverse(block, tables, &tile)
                case 6:
                    drawCached(UInt16(data.get(16)), tables, &tile)
                default:
                    drawCached(drawn &+ 1, tables, &tile)
                }
                writeTile(scan, tile)
                before = here
                if scan.advance() {
                    for stream in [commands, data] {
                        var stream = stream
                        let got = stream.get(8)
                        if got != Self.mark { throw Failure.mark(want: Self.mark, got: got) }
                    }
                    return
                }
            }
            if data.past { throw Failure.overrun }
        }
    }

    private func copyRecord(from source: Int, to index: Int) {
        precision[index] = precision[source]
        for k in 0..<64 { codedY[index * 64 + k] = codedY[source * 64 + k] }
        codedCr[index] = codedCr[source]
        codedCb[index] = codedCb[source]
        hasChroma[index] = hasChroma[source]
        tileUpdate[index] = tileUpdate[source]
        copiedFrom[index] = copiedFrom[source]
        copiedAt[index] = copiedAt[source]
    }

    // MARK: Partial update

    private func partial(_ rect: Rect, _ body: [UInt8]) throws {
        guard body.count >= 3 else { throw Failure.short(kind: 1, length: body.count) }
        guard let luminance else { throw Failure.noTables }
        let tables = Tables(luminance: luminance, chrominance: chrominance)
        let crCount = min(body[1], 64)
        let cbCount = min(body[2], 64)
        var bits = Bits(body, at: 3)
        var scan = Scan(rect: rect, across: tilesAcross)
        var tile = [UInt32](repeating: 0, count: 64)
        while true {
            let index = scan.index
            guard index < tileUpdate.count else { throw Failure.bounds }
            switch bits.get(2) {
            case 0:
                break
            case 1:
                readTile(scan, into: &tile)
                let coded = Coded(
                    precision: precision[index],
                    y: Array(codedY[index * 64..<index * 64 + 64]),
                    cr: hasChroma[index] ? codedCr[index] : nil,
                    cb: hasChroma[index] ? codedCb[index] : nil
                )
                let entry = try refine(&bits, coded, crCount: crCount, cbCount: cbCount)
                Self.inverse(entry.block, tables, &tile)
                cacheEntry(entry)
                writeTile(scan, tile)
            case 2:
                let from = copiedFrom[index]
                if from >= 0, from < tileUpdate.count, tileUpdate[from] == tileUpdate[index] {
                    readTile(scan, into: &tile)
                    copy(into: &tile, at: copiedAt[index])
                    writeTile(scan, tile)
                }
            default:
                let entry = bits.bit() ? drawn &+ 1 : UInt16(bits.get(16))
                readTile(scan, into: &tile)
                drawCached(entry, tables, &tile)
                writeTile(scan, tile)
            }
            if scan.advance() {
                for want in Self.partialMarks {
                    let got = bits.get(8)
                    if got != want { throw Failure.mark(want: want, got: got) }
                }
                return
            }
            if bits.past { throw Failure.overrun }
        }
    }

    // MARK: Framebuffer

    /// The tile at `scan`, black past the framebuffer's edge.
    private func readTile(_ scan: Scan, into tile: inout [UInt32]) {
        let (w, h) = scan.clipped
        for i in 0..<64 { tile[i] = Self.black }
        for row in 0..<h {
            let start = (scan.y + row) * width + scan.x
            for column in 0..<w { tile[row * 8 + column] = pixels[start + column] }
        }
    }

    private func writeTile(_ scan: Scan, _ tile: [UInt32]) {
        let (w, h) = scan.clipped
        for row in 0..<h {
            let start = (scan.y + row) * width + scan.x
            for column in 0..<w { pixels[start + column] = tile[row * 8 + column] }
        }
    }

    /// Eight rows of eight from `at`, the framebuffer read as one run of rows. A row
    /// starting before it is left as it was, and so is a pixel after its end.
    private func copy(into tile: inout [UInt32], at: Int) {
        for row in 0..<8 {
            let start = at + row * width
            if start < 0 { continue }
            for column in 0..<8 where start + column < pixels.count {
                tile[row * 8 + column] = pixels[start + column]
            }
        }
    }

    private func drawCached(_ entry: UInt16, _ tables: Tables, _ tile: inout [UInt32]) {
        guard entry != 0, entry <= Self.cacheReadMax, UInt32(entry) <= cached,
              !cache.isEmpty else { return }
        let base = Int(entry) * Self.cachedLength
        var block = Block()
        for k in 0..<Self.cachedY { block.y[Self.natural[k]] = Int16(cache[base + k]) }
        for k in 0..<Self.cachedCr { block.cr[Self.natural[k]] = Int16(cache[base + Self.cachedY + k]) }
        for k in 0..<Self.cachedCb { block.cb[Self.natural[k]] = Int16(cache[base + Self.cachedY + Self.cachedCr + k]) }
        Self.inverse(block, tables, &tile)
        drawn = entry
    }

    private func cacheEntry(_ entry: Refined) {
        if cache.isEmpty {
            cache = [Int8](repeating: 0, count: (Int(Self.cacheReadMax) + 1) * Self.cachedLength)
        }
        cached &+= 1
        written = written == Self.cacheWriteMax ? 1 : written + 1
        let base = Int(written) * Self.cachedLength
        for k in 0..<Self.cachedY { cache[base + k] = entry.y[k] }
        for k in 0..<Self.cachedCr { cache[base + Self.cachedY + k] = entry.cr[k] }
        for k in 0..<Self.cachedCb { cache[base + Self.cachedY + Self.cachedCr + k] = entry.cb[k] }
    }

    // MARK: Streams

    /// How many tiles a command covers: `0` one; `1` and four bits below 15, that
    /// plus two; `1`, `1111` and up to three base-128 bytes, that plus 17.
    static func tilesCovered(_ bits: inout Bits) -> UInt32 {
        if !bits.bit() { return 1 }
        let short = bits.get(4)
        if short != 15 { return short + 2 }
        let first = bits.get(8)
        if first & 0x80 == 0 { return first + 17 }
        let second = bits.get(8)
        if second & 0x80 == 0 { return (second << 7 | (first & 0x7f)) + 17 }
        let third = bits.get(8)
        return (third << 14 | (second & 0x7f) << 7 | (first & 0x7f)) + 17
    }

    static func signedNumber(_ bits: inout Bits) throws -> Int16 {
        var ones: UInt32 = 0
        while bits.bit() {
            ones += 1
            if ones == 39 { throw Failure.coefficients }
        }
        let magnitude: UInt32
        switch ones {
        case 0:
            if !bits.bit() { return 0 }
            magnitude = 1
        case 1: magnitude = 2 + bits.get(1)
        case 2: magnitude = 4 + bits.get(2)
        default: magnitude = 8 * (ones - 2) + bits.get(3)
        }
        let value = Int16(truncatingIfNeeded: magnitude)
        return bits.bit() ? 0 &- value : value
    }

    /// A row mask, then a pixel mask for each row whose bit is clear.
    static func masked(_ data: inout Bits, _ tile: inout [UInt32], set: UInt32, clear: UInt32) {
        let rows = data.get(8)
        for row in 0..<8 {
            if rows & (0x80 >> UInt32(row)) != 0 {
                for column in 0..<8 { tile[row * 8 + column] = set }
                continue
            }
            let mask = data.get(8)
            for column in 0..<8 {
                tile[row * 8 + column] = mask & (0x80 >> UInt32(column)) != 0 ? set : clear
            }
        }
    }

    /// 8-bit Y, then the top six bits of Cb and of Cr.
    static func colour(_ data: inout Bits) -> UInt32 {
        let y = UInt8(data.get(8))
        let cb = UInt8(truncatingIfNeeded: data.get(6) << 2)
        let cr = UInt8(truncatingIfNeeded: data.get(6) << 2)
        return ycc(y, cb, cr)
    }

    /// JPEG's YCbCr to RGB with the reference library's fixed-point constants.
    static func ycc(_ y: UInt8, _ cb: UInt8, _ cr: UInt8) -> UInt32 {
        let oneHalf: Int32 = 1 << 15
        let cb = Int32(cb) - 128, cr = Int32(cr) - 128, y = Int32(y)
        let r = y + ((91_881 * cr + oneHalf) >> 16)
        let g = y + ((-46_802 * cr + -22_554 * cb + oneHalf) >> 16)
        let b = y + ((116_130 * cb + oneHalf) >> 16)
        func clamp(_ v: Int32) -> UInt32 { UInt32(min(max(v, 0), 255)) }
        return opaque | clamp(r) << 16 | clamp(g) << 8 | clamp(b)
    }

    // MARK: Coefficients

    struct Block {
        var y = [Int16](repeating: 0, count: 64)
        var cb = [Int16](repeating: 0, count: 64)
        var cr = [Int16](repeating: 0, count: 64)
    }

    struct Tables {
        let luminance: [Int32]
        let chrominance: [Int32]
    }

    struct Coded {
        let precision: UInt8
        let y: [Int8]
        let cr: Int8?
        let cb: Int8?
    }

    enum Saved {
        case coded(precision: UInt8, y: [Int8], cr: Int8, cb: Int8)
        /// The previous DCT tile's record over again, for a tile that copies it.
        case last
        case nothing
    }

    /// A full update's DCT tile: a copy bit, chroma and precision bits, the chroma
    /// DCs where sent, Y's DC, then Y's AC coefficients.
    static func expandBlock(
        _ data: inout Bits,
        previous: Block,
        precisions: (UInt8, UInt8),
        hasLast: Bool
    ) throws -> (Block, Saved) {
        var block = Block()
        if data.bit() {
            guard hasLast else { return (block, .nothing) }
            block.y = previous.y
            block.cb[0] = previous.cb[0]
            block.cr[0] = previous.cr[0]
            return (block, .last)
        }
        let keep = data.bit()
        let precision = data.bit() ? precisions.1 : precisions.0
        if keep {
            block.cb[0] = previous.cb[0]
            block.cr[0] = previous.cr[0]
        } else {
            block.cb[0] = (previous.cb[0] / 2 &- (try signedNumber(&data))) &* 2
            block.cr[0] = (previous.cr[0] / 2 &- (try signedNumber(&data))) &* 2
        }
        block.y[0] = previous.y[0] &- (try signedNumber(&data))

        let fine = precision >= 15
        var k = 1
        var saved = true
        scan: while k < 64 {
            let early = k < 6
            let below = UInt8(k) < precision
            let shift: Int32 = switch (fine, below) {
            case (false, true): 3
            case (false, false): 4
            case (true, true): 1
            case (true, false): 3
            }
            if data.bit() {
                var ones: UInt32 = 0
                while data.bit() {
                    ones += 1
                    if early && ones == 33 { throw Failure.coefficients }
                    if !early && ones == 19 {
                        // The viewer keeps what it has and leaves the record as it was.
                        saved = false
                        break scan
                    }
                }
                let magnitude: Int32
                if early {
                    magnitude = ones < 4
                        ? 2 + 4 * Int32(ones) + Int32(data.get(2))
                        : 18 + 8 * (Int32(ones) - 4) + Int32(data.get(3))
                } else {
                    switch ones {
                    case 0: magnitude = 2 + Int32(data.get(1))
                    case 1: magnitude = 4 + Int32(data.get(2))
                    default: magnitude = 8 * (Int32(ones) - 1) + Int32(data.get(3))
                    }
                }
                let value = data.bit() ? -magnitude : magnitude
                block.y[natural[k]] = Int16(truncatingIfNeeded: value << shift)
                k += 1
                continue
            }
            let unit = Int16(1) << Int16(shift)
            switch data.get(2) {
            case 0b00:
                k += 1
            case 0b10:
                block.y[natural[k]] = unit
                k += 1
            case 0b11:
                block.y[natural[k]] = -unit
                k += 1
            default:
                if !data.bit() { break scan }
                let r = data.get(2)
                var run = r + 3
                if r == 3 {
                    while true {
                        let more = data.get(3)
                        run += more
                        if more != 7 || k + Int(run & 0xff) >= 64 { break }
                    }
                    if k + Int(run & 0xff) > 63 { throw Failure.coefficients }
                    k += Int(run & 0xff)
                } else {
                    k += Int(run)
                }
            }
        }
        guard saved else { return (block, .nothing) }
        let y = (0..<64).map { Int8(truncatingIfNeeded: block.y[natural[$0]]) }
        return (block, .coded(
            precision: precision,
            y: y,
            cr: Int8(truncatingIfNeeded: block.cr[0]),
            cb: Int8(truncatingIfNeeded: block.cb[0])
        ))
    }

    struct Refined {
        var y: [Int8]
        var cr: [Int8]
        var cb: [Int8]
        var crBlock: [Int16]
        var cbBlock: [Int16]

        var block: Block {
            var block = Block()
            for (k, coefficient) in y.enumerated() { block.y[natural[k]] = Int16(coefficient) }
            block.cr = crBlock
            block.cb = cbBlock
            return block
        }
    }

    /// A partial update's code 1: the bits the full update left out of a tile's Y
    /// coefficients, and its chrominance as JPEG codes it.
    private func refine(_ bits: inout Bits, _ coded: Coded, crCount: UInt8, cbCount: UInt8) throws -> Refined {
        let natural = Self.natural
        let precision = Int(coded.precision)
        let count = Int(bits.get(6)) + 1
        var y = [Int8](repeating: 0, count: 64)
        y[0] = coded.y[0]
        func further(_ bits: inout Bits, _ coefficient: Int8, _ n: UInt32) -> Int8 {
            let more = Int8(truncatingIfNeeded: bits.get(n))
            return coefficient &+ (coefficient < 0 ? 0 &- more : more)
        }
        let below = min(count, precision)
        if below > 1 {
            for k in 1..<below {
                let coefficient = coded.y[k]
                if precision < 15 {
                    y[k] = coefficient == 0
                        ? Int8(truncatingIfNeeded: try Self.signedNumber(&bits))
                        : further(&bits, coefficient, 3)
                } else if coefficient == 0 {
                    // Below a fine tile's precision a zero is near enough: a bit, and
                    // when set a sign for 1 or −1.
                    y[k] = !bits.bit() ? 0 : (bits.bit() ? -1 : 1)
                } else {
                    y[k] = further(&bits, coefficient, 1)
                }
            }
        }
        let from = max(precision, 1)
        if count > from {
            for k in from..<count {
                let coefficient = coded.y[k]
                y[k] = coefficient == 0
                    ? Int8(truncatingIfNeeded: try Self.signedNumber(&bits))
                    : further(&bits, coefficient, precision < 15 ? 4 : 3)
            }
        }

        func chroma(_ dc: Int8?, _ count: UInt8) throws -> [Int16] {
            guard let dc else { throw Failure.unrefinable }
            var block = [Int16](repeating: 0, count: 64)
            let bit = bits.bit()
            if dc == 0 {
                block[0] = !bit ? 0 : (bits.bit() ? -1 : 1)
            } else {
                let step: Int8 = bit ? 1 : 0
                block[0] = Int16(dc &+ (dc < 0 ? -step : step))
            }
            var k = 0
            while k < Int(count) {
                let symbol = huffman.decode(&bits)
                let run = Int(symbol >> 4), size = UInt32(symbol & 15)
                if size == 0 {
                    if run != 15 { break }
                    k += 15
                } else {
                    k += run
                    var value = Int32(bits.get(size))
                    if value < 1 << (size - 1) { value = value + 1 - (1 << size) }
                    block[natural[k + 1]] = Int16(truncatingIfNeeded: value)
                }
                k += 1
            }
            return block
        }
        let crBlock = try chroma(coded.cr, crCount)
        let cbBlock = try chroma(coded.cb, cbCount)
        return Refined(
            y: y,
            cr: (0..<Self.cachedCr).map { Int8(truncatingIfNeeded: crBlock[natural[$0]]) },
            cb: (0..<Self.cachedCb).map { Int8(truncatingIfNeeded: cbBlock[natural[$0]]) },
            crBlock: crBlock,
            cbBlock: cbBlock
        )
    }

    /// JPEG's standard luminance AC Huffman table, which a refinement's chroma uses.
    struct Huffman {
        static let bits: [Int32] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d]
        static let values: [UInt8] = [
            0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
            0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
            0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
            0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
            0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
            0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
            0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
            0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
            0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
            0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
            0xf9, 0xfa,
        ]
        /// The largest code of each length, or -1; the first value of each length less its first code.
        var max = [Int32](repeating: -1, count: 17)
        var offset = [Int32](repeating: 0, count: 17)

        init() {
            var code: Int32 = 0, first: Int32 = 0
            for (index, count) in Self.bits.enumerated() {
                let length = index + 1
                if count > 0 {
                    offset[length] = first - code
                    code += count
                    max[length] = code - 1
                    first += count
                }
                code <<= 1
            }
        }

        /// The next symbol, or 0 (end of block) for a code no length has.
        func decode(_ bits: inout Bits) -> UInt8 {
            var code: Int32 = 0
            for length in 1...16 {
                code = code << 1 | Int32(bits.get(1))
                if code <= max[length] { return Self.values[Int(code + offset[length])] }
            }
            _ = bits.get(1)
            return 0
        }
    }

    // MARK: Inverse transform

    static func inverse(_ block: Block, _ tables: Tables, _ tile: inout [UInt32]) {
        // Thousands of tiles a frame: no allocation per tile.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 192) { samples in
            let y = samples.baseAddress!, cb = y + 64, cr = y + 128
            idct(block.y, tables.luminance, into: y)
            idct(block.cb, tables.chrominance, into: cb)
            idct(block.cr, tables.chrominance, into: cr)
            tile.withUnsafeMutableBufferPointer { tile in
                for i in 0..<64 { tile[i] = ycc(y[i], cb[i], cr[i]) }
            }
        }
    }

    static func idct(_ coefficients: [Int16], _ quantization: [Int32]) -> [UInt8] {
        [UInt8](unsafeUninitializedCapacity: 64) { samples, count in
            idct(coefficients, quantization, into: samples.baseAddress!)
            count = 64
        }
    }

    /// The JPEG reference library's integer inverse DCT (`jidctint.c`) and range limit.
    static func idct(_ coefficients: [Int16], _ quantization: [Int32], into samples: UnsafeMutablePointer<UInt8>) {
        let constBits: Int64 = 13, pass1Bits: Int64 = 2
        func descale(_ x: Int64, _ n: Int64) -> Int64 { (x + (1 << (n - 1))) >> n }
        /// Eight values in, eight out, in place.
        func butterfly(_ v: UnsafeMutablePointer<Int64>) {
            let z1 = (v[2] + v[6]) * 4433
            let tmp2 = z1 + v[6] * -15137
            let tmp3 = z1 + v[2] * 6270
            let tmp0 = (v[0] + v[4]) << constBits
            let tmp1 = (v[0] - v[4]) << constBits
            let tmp10 = tmp0 + tmp3, tmp13 = tmp0 - tmp3, tmp11 = tmp1 + tmp2, tmp12 = tmp1 - tmp2
            var t0 = v[7], t1 = v[5], t2 = v[3], t3 = v[1]
            let a1 = t0 + t3, a2 = t1 + t2, a3 = t0 + t2, a4 = t1 + t3
            let z5 = (a3 + a4) * 9633
            t0 *= 2446
            t1 *= 16819
            t2 *= 25172
            t3 *= 12299
            let b1 = a1 * -7373
            let b2 = a2 * -20995
            let b3 = a3 * -16069 + z5
            let b4 = a4 * -3196 + z5
            t0 += b1 + b3
            t1 += b2 + b4
            t2 += b2 + b3
            t3 += b1 + b4
            (v[0], v[1], v[2], v[3]) = (tmp10 + t3, tmp11 + t2, tmp12 + t1, tmp13 + t0)
            (v[4], v[5], v[6], v[7]) = (tmp13 - t0, tmp12 - t1, tmp11 - t2, tmp10 - t3)
        }
        func limit(_ x: Int64) -> UInt8 {
            let i = UInt32(truncatingIfNeeded: Int32(truncatingIfNeeded: x) & 1023)
            switch i {
            case 0..<128: return UInt8(i + 128)
            case 128..<512: return 255
            case 512..<896: return 0
            default: return UInt8(i - 896)
            }
        }
        coefficients.withUnsafeBufferPointer { coefficients in
        quantization.withUnsafeBufferPointer { quantization in
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: 64) { workspace in
        withUnsafeTemporaryAllocation(of: Int64.self, capacity: 8) { v in
            let v = v.baseAddress!
            for column in 0..<8 {
                func at(_ row: Int) -> Int64 {
                    Int64(coefficients[row * 8 + column]) * Int64(quantization[row * 8 + column])
                }
                if (1..<8).allSatisfy({ coefficients[$0 * 8 + column] == 0 }) {
                    let dc = Int32(truncatingIfNeeded: at(0) << pass1Bits)
                    for row in 0..<8 { workspace[row * 8 + column] = dc }
                    continue
                }
                for row in 0..<8 { v[row] = at(row) }
                butterfly(v)
                for row in 0..<8 {
                    workspace[row * 8 + column] = Int32(truncatingIfNeeded: descale(v[row], constBits - pass1Bits))
                }
            }
            for row in 0..<8 {
                let line = row * 8
                if (1..<8).allSatisfy({ workspace[line + $0] == 0 }) {
                    let value = limit(descale(Int64(workspace[line]), pass1Bits + 3))
                    for i in 0..<8 { samples[line + i] = value }
                    continue
                }
                for i in 0..<8 { v[i] = Int64(workspace[line + i]) }
                butterfly(v)
                for i in 0..<8 { samples[line + i] = limit(descale(v[i], constBits + pass1Bits + 3)) }
            }
        }
        }
        }
        }
    }

    // MARK: Scan

    struct Rect {
        let x: Int, y: Int, w: Int, h: Int
    }

    /// A rectangle's tiles in rows, left to right and top to bottom.
    struct Scan {
        let rect: Rect
        let across: Int
        var dx = 0, dy = 0
        var index: Int
        var row: Int

        init(rect: Rect, across: Int) {
            self.rect = rect
            self.across = across
            index = (rect.y >> 3) * across + (rect.x >> 3)
            row = index
        }

        var x: Int { rect.x + dx }
        var y: Int { rect.y + dy }
        func at(_ width: Int) -> Int { y * width + x }
        var clipped: (Int, Int) { (min(rect.w - dx, 8), min(rect.h - dy, 8)) }

        /// On to the next tile. Returns whether the one just done was the last.
        mutating func advance() -> Bool {
            dx += 8
            if dx < rect.w {
                index += 1
                return false
            }
            dy += 8
            if dy >= rect.h { return true }
            dx = 0
            row += across
            index = row
            return false
        }
    }
}
