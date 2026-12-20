import Darwin
import os
import XCTest
@testable import KVMCore

final class H264DecoderThreadingTests: XCTestCase {
    /// Sessions are @MainActor, so a decode loop that inherited their isolation would stall
    /// whenever the UI is busy. `decodeAll` must hop off the main thread.
    @MainActor
    func test_decodeAllRunsOffTheMainThread() async throws {
        let decoder = H264Decoder { _ in }
        var frames = FrameIterator(remaining: 3)
        let ranOnMain = OSAllocatedUnfairLock(initialState: [Bool]())
        XCTAssertNotEqual(pthread_main_np(), 0, "probe must detect the main thread")

        try await decoder.decodeAll(from: &frames) { element in
            ranOnMain.withLock { $0.append(pthread_main_np() != 0) }
            return element
        }

        XCTAssertEqual(ranOnMain.withLock { $0 }, [false, false, false])
    }

    /// Yields `nil` frames (GLKVM's no-signal marker), so no VideoToolbox work is needed.
    private struct FrameIterator: AsyncIteratorProtocol {
        var remaining: Int

        mutating func next() async throws -> H264StreamFrame?? {
            guard remaining > 0 else { return nil }
            remaining -= 1
            return .some(nil)
        }
    }
}
