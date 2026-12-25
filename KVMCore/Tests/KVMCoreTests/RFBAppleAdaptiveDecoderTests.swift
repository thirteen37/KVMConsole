import XCTest
@testable import KVMCore

/// Ported from zDesk's `frontend/wasm/apple-adaptive` tests (MIT).
final class RFBAppleAdaptiveDecoderTests: XCTestCase {
    typealias Decoder = RFBAppleAdaptiveDecoder
    let white = Decoder.white
    let black = Decoder.black

    /// A stream written most significant bit first, padded with zeros.
    final class Writer {
        var bytes: [UInt8] = []
        var window: UInt64 = 0
        var held: UInt32 = 0

        @discardableResult
        func put(_ value: UInt32, _ bits: UInt32) -> Writer {
            window = window << UInt64(bits) | (UInt64(value) & ((1 << UInt64(bits)) - 1))
            held += bits
            while held >= 8 {
                held -= 8
                bytes.append(UInt8(truncatingIfNeeded: window >> UInt64(held)))
            }
            return self
        }

        @discardableResult
        func bits(_ text: String) -> Writer {
            for bit in text where !bit.isWhitespace {
                put(bit == "1" ? 1 : 0, 1)
            }
            return self
        }

        func done() -> [UInt8] {
            if held > 0 { put(0, 8 - held) }
            defer { bytes = [] }
            return bytes
        }
    }

    /// Tables of ones, so a coefficient is its own dequantized value.
    func tables() -> [UInt8] { [2] + [UInt8](repeating: 1, count: 128) }

    func full(_ commands: inout Writer, _ data: inout Writer) -> [UInt8] {
        commands.put(0x6d, 8)
        data.put(0x6d, 8)
        let c = commands.done(), d = data.done()
        let offset = 6 + c.count
        return [0, 3, 5, UInt8(offset >> 16 & 0xff), UInt8(offset >> 8 & 0xff), UInt8(offset & 0xff)] + c + d
    }

    func decoder(_ w: Int, _ h: Int) throws -> Decoder {
        let decoder = Decoder()
        decoder.resize(width: w, height: h)
        XCTAssertFalse(try decoder.decode(x: 0, y: 0, width: 0, height: 0, body: tables()))
        return decoder
    }

    func tile(_ decoder: Decoder, _ x: Int, _ y: Int) -> [UInt32] {
        (0..<64).map { decoder.pixels[(y + $0 / 8) * decoder.width + x + $0 % 8] }
    }

    func rgb(_ r: UInt32, _ g: UInt32, _ b: UInt32) -> UInt32 { 0xff00_0000 | r << 16 | g << 8 | b }

    /// A command, after the one bit the stream starts with, covering one tile.
    func one(_ command: UInt32) -> Writer {
        var w = Writer()
        w.bits("0").put(command, 3)
        w.bits("0")
        return w
    }

    func test_aWhiteTileFillsTheTileAndNothingElse() throws {
        let d = try decoder(16, 8)
        var c = one(0), data = Writer()
        XCTAssertTrue(try d.decode(x: 0, y: 0, width: 8, height: 8, body: full(&c, &data)))
        XCTAssertTrue(tile(d, 0, 0).allSatisfy { $0 == white })
        XCTAssertTrue(tile(d, 8, 0).allSatisfy { $0 == black })
    }

    func test_aRepeatCoversTheTilesInRowsAndClipsTheEdges() throws {
        let d = try decoder(24, 16)
        var c = Writer(), data = Writer()
        c.bits("0").put(0, 3)
        c.bits("1 0011").put(0, 3)
        c.bits("0")
        XCTAssertTrue(try d.decode(x: 0, y: 0, width: 20, height: 12, body: full(&c, &data)))
        for y in 0..<16 {
            for x in 0..<24 {
                XCTAssertEqual(d.pixels[y * 24 + x], x < 20 && y < 12 ? white : black, "\(x),\(y)")
            }
        }
    }

    func test_aRepeatOfMoreThanSixteenIsCountedInSevenBitGroups() {
        var w = Writer()
        w.bits("0 1 0011 1 1111").put(3, 8)
        w.bits("1 1111").put(0x80 | 5, 8).put(2, 8)
        var reader = RFBAppleAdaptiveBits(w.done(), at: 0)
        XCTAssertEqual(Decoder.tilesCovered(&reader), 1)
        XCTAssertEqual(Decoder.tilesCovered(&reader), 5)
        XCTAssertEqual(Decoder.tilesCovered(&reader), 3 + 17)
        XCTAssertEqual(Decoder.tilesCovered(&reader), (2 << 7 | 5) + 17)
    }

    func test_aBlackAndWhiteTileIsARowMaskThenItsPixels() throws {
        let d = try decoder(8, 8)
        var c = one(3), data = Writer()
        data.put(0b0111_1111, 8).put(0b1000_0001, 8)
        _ = try d.decode(x: 0, y: 0, width: 8, height: 8, body: full(&c, &data))
        let p = tile(d, 0, 0)
        XCTAssertEqual(Array(p[..<8]), [white, black, black, black, black, black, black, white])
        XCTAssertTrue(p[8...].allSatisfy { $0 == white })
    }

    func test_aColouredTileIsOneColourOrTwoAndMayTakeTheLastOnesAgain() throws {
        let d = try decoder(32, 8)
        var c = Writer(), data = Writer()
        c.bits("0").put(4, 3)
        c.bits("1 0010")
        data.bits("0 0").put(76, 8).put(32, 6).put(32, 6)
        data.bits("1 0").put(76, 8).put(21, 6).put(63, 6).put(29, 8).put(63, 6).put(26, 6)
        data.put(0, 8)
        for _ in 0..<8 { data.put(0b1111_0000, 8) }
        data.bits("0 1")
        data.bits("1 1").put(0xff, 8)
        _ = try d.decode(x: 0, y: 0, width: 32, height: 8, body: full(&c, &data))
        let grey = Decoder.ycc(76, 128, 128)
        XCTAssertEqual(grey, rgb(76, 76, 76))
        XCTAssertTrue(tile(d, 0, 0).allSatisfy { $0 == grey })
        let red = Decoder.ycc(76, 84, 252), blue = Decoder.ycc(29, 252, 104)
        XCTAssertEqual(Array(tile(d, 8, 0)[..<8]), [red, red, red, red, blue, blue, blue, blue])
        XCTAssertTrue(tile(d, 16, 0).allSatisfy { $0 == grey })
        XCTAssertTrue(tile(d, 24, 0).allSatisfy { $0 == red }, "a row whose bit is set is the first colour")
    }

    func test_copiesTakeTheTileBeforeAndTheTileAbove() throws {
        let d = try decoder(16, 16)
        var c = Writer(), data = Writer()
        c.bits("0").put(0, 3)
        c.bits("0").put(1, 3)
        c.bits("0").put(2, 3)
        c.bits("0").put(3, 3)
        c.bits("0")
        for _ in 0..<9 { data.put(0, 8) }
        _ = try d.decode(x: 0, y: 0, width: 16, height: 16, body: full(&c, &data))
        XCTAssertTrue(tile(d, 8, 0).allSatisfy { $0 == white })
        XCTAssertTrue(tile(d, 0, 8).allSatisfy { $0 == white })
        XCTAssertTrue(tile(d, 8, 8).allSatisfy { $0 == black })
    }

    /// A DCT tile whose Y DC is −8 and the rest nothing: a flat 127 grey.
    func flatTile(_ data: inout Writer) {
        data.bits("0 0 0")
        data.bits("00 00")
        data.bits("1110 000 0")
        data.bits("0 01 0")
    }

    func test_aDCTTileIsInvertedByTheReferenceTransform() throws {
        let d = try decoder(8, 8)
        var c = one(5), data = Writer()
        flatTile(&data)
        _ = try d.decode(x: 0, y: 0, width: 8, height: 8, body: full(&c, &data))
        XCTAssertTrue(tile(d, 0, 0).allSatisfy { $0 == rgb(127, 127, 127) })
    }

    func refinementBody(_ refinement: inout Writer) -> [UInt8] {
        refinement.put(0x6d, 8).put(0x76, 8).put(0x73, 8)
        return [1, 14, 19] + refinement.done()
    }

    func test_aRefinedTileIsCachedAndDrawnAgainByItsIndex() throws {
        let d = try decoder(16, 8)
        var c = Writer(), data = Writer()
        c.bits("0").put(5, 3)
        c.bits("0").put(0, 3)
        c.bits("0")
        flatTile(&data)
        _ = try d.decode(x: 0, y: 0, width: 16, height: 8, body: full(&c, &data))

        var r = Writer()
        r.bits("01").put(0, 6)
        r.bits("0 1010")
        r.bits("0 1010")
        XCTAssertTrue(try d.decode(x: 0, y: 0, width: 8, height: 8, body: refinementBody(&r)))
        XCTAssertTrue(tile(d, 0, 0).allSatisfy { $0 == rgb(127, 127, 127) })
        XCTAssertTrue(tile(d, 8, 0).allSatisfy { $0 == white })

        var later = one(7), empty = Writer()
        XCTAssertTrue(try d.decode(x: 8, y: 0, width: 8, height: 8, body: full(&later, &empty)))
        XCTAssertTrue(tile(d, 8, 0).allSatisfy { $0 == rgb(127, 127, 127) })
    }

    func test_aTileTheFullUpdateDidNotCodeCannotBeRefined() throws {
        let d = try decoder(8, 8)
        var c = one(0), data = Writer()
        _ = try d.decode(x: 0, y: 0, width: 8, height: 8, body: full(&c, &data))
        var r = Writer()
        r.bits("01").put(0, 6)
        r.bits("0 1010")
        r.bits("0 1010")
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 8, height: 8, body: [1, 14, 19] + r.done())) {
            XCTAssertEqual($0 as? RFBAppleAdaptiveError, .unrefinable)
        }
    }

    func test_aPartialCopyRepeatsTheFullUpdatesCopy() throws {
        let d = try decoder(16, 8)
        var c = Writer(), data = Writer()
        c.bits("0").put(0, 3)
        c.bits("0").put(1, 3)
        c.bits("0")
        _ = try d.decode(x: 0, y: 0, width: 16, height: 8, body: full(&c, &data))
        d.pixels[8] = black
        d.pixels[0] = rgb(1, 2, 3)
        var r = Writer()
        r.bits("00 10")
        _ = try d.decode(x: 0, y: 0, width: 16, height: 8, body: refinementBody(&r))
        XCTAssertEqual(d.pixels[8], rgb(1, 2, 3), "copied again from where the copy came from")
    }

    func test_whatDoesNotFitOrDoesNotEndOnItsMarkIsRefused() throws {
        let d = Decoder()
        d.resize(width: 8, height: 8)
        var c = one(0), data = Writer()
        let body = full(&c, &data)
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 8, height: 8, body: body)) {
            XCTAssertEqual($0 as? RFBAppleAdaptiveError, .noTables)
        }
        _ = try d.decode(x: 0, y: 0, width: 0, height: 0, body: tables())
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 16, height: 8, body: body))
        var cut = body
        cut[cut.count - 1] = 0
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 8, height: 8, body: cut)) {
            XCTAssertEqual($0 as? RFBAppleAdaptiveError, .mark(want: 0x6d, got: 0))
        }
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 0, height: 0, body: [2, 1]))
        XCTAssertThrowsError(try d.decode(x: 0, y: 0, width: 8, height: 8, body: [7]))
    }

    func test_theReferenceTransformMatchesItsKnownOutputs() {
        var coefficients = [Int16](repeating: 0, count: 64)
        coefficients[0] = 80
        let ones = [Int32](repeating: 1, count: 64)
        XCTAssertTrue(Decoder.idct(coefficients, ones).allSatisfy { $0 == 138 })
        coefficients = [Int16](repeating: 0, count: 64)
        coefficients[1] = 100
        let samples = Decoder.idct(coefficients, ones)
        for rowStart in stride(from: 0, to: 64, by: 8) {
            let row = Array(samples[rowStart..<rowStart + 8])
            XCTAssertEqual(row, Array(samples[0..<8]))
            for x in 0..<4 {
                XCTAssertEqual(Int(row[x]) - 128, 128 - Int(row[7 - x]))
            }
            XCTAssertTrue(row[0] > row[3] && row[3] > 128)
        }
    }

    /// Busy blocks through the whole transform, against what the reference port gave.
    func test_busyBlocksInvertAsTheReferencePortDid() {
        var seed: UInt64 = 0x9e37_79b9_7f4a_7c15
        func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 33
        }
        let tables = Decoder.Tables(
            luminance: (0..<64).map { _ in Int32(next() % 40 + 1) },
            chrominance: (0..<64).map { _ in Int32(next() % 40 + 1) }
        )
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var tile = [UInt32](repeating: 0, count: 64)
        for _ in 0..<500 {
            var block = Decoder.Block()
            for k in 0..<64 where next() % 3 == 0 {
                block.y[k] = Int16(truncatingIfNeeded: Int(next() % 512) - 256)
                block.cb[k] = Int16(truncatingIfNeeded: Int(next() % 64) - 32)
                block.cr[k] = Int16(truncatingIfNeeded: Int(next() % 64) - 32)
            }
            Decoder.inverse(block, tables, &tile)
            for pixel in tile { hash = (hash ^ UInt64(pixel)) &* 0x100_0000_01b3 }
        }
        XCTAssertEqual(hash, 1_572_632_066_973_728_569)
    }

    func test_bgraBytesCopyTheRectangle() throws {
        let d = try decoder(16, 8)
        var c = one(0), data = Writer()
        _ = try d.decode(x: 8, y: 0, width: 8, height: 8, body: full(&c, &data))
        let bytes = d.bgraBytes(x: 8, y: 0, width: 8, height: 2)
        XCTAssertEqual(bytes.count, 8 * 2 * 4)
        XCTAssertTrue(bytes.allSatisfy { $0 == 0xff })
    }
}
