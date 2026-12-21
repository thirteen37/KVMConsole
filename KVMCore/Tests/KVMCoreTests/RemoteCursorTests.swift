import XCTest
import zlib
@testable import KVMCore

final class RemoteCursorTests: XCTestCase {
    func test_appleCursorIsBGRXPixelsThenASeparateAlphaPlane() throws {
        // Two pixels: red at alpha 255, blue at alpha 0. The fourth BGRX byte is not alpha.
        let raw: [UInt8] = [0, 0, 255, 7, 255, 0, 0, 9, 255, 0]
        let cursor = try XCTUnwrap(RemoteCursor(appleWidth: 2, height: 1, hotspotX: 1, hotspotY: 0, inflated: Data(raw)))
        XCTAssertEqual(Array(cursor.rgba), [255, 0, 0, 255, 0, 0, 255, 0])
        XCTAssertEqual(cursor.hotspotX, 1)
        XCTAssertNotNil(cursor.cgImage)
    }

    func test_appleCursorRefusesTheWrongSize() {
        XCTAssertNil(RemoteCursor(appleWidth: 2, height: 1, hotspotX: 0, hotspotY: 0, inflated: Data(count: 9)))
        XCTAssertNil(RemoteCursor(appleWidth: 0, height: 1, hotspotX: 0, hotspotY: 0, inflated: Data()))
    }

    func test_appleCursorCacheStoresAndSelects() throws {
        var cache = RFBAppleCursorCache()
        let raw: [UInt8] = [0, 0, 255, 0, 255]
        var compressed = [UInt8](repeating: 0, count: 64)
        var length = uLongf(compressed.count)
        XCTAssertEqual(compress(&compressed, &length, raw, uLong(raw.count)), Z_OK)
        let stored = try XCTUnwrap(cache.accept(id: 7, width: 1, height: 1, hotspotX: 0, hotspotY: 0, deflated: Data(compressed[..<Int(length)])))
        XCTAssertEqual(Array(stored.rgba), [255, 0, 0, 255])
        XCTAssertEqual(cache.accept(id: 7, width: 0, height: 0, hotspotX: 0, hotspotY: 0, deflated: Data()), stored)
        XCTAssertNil(cache.accept(id: 8, width: 0, height: 0, hotspotX: 0, hotspotY: 0, deflated: Data()))
        XCTAssertNil(cache.accept(id: 9, width: 1, height: 1, hotspotX: 0, hotspotY: 0, deflated: Data([1, 2, 3])))
    }
}
