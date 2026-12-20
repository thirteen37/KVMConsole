import XCTest
@testable import KVMCore

final class H264StreamBufferingTests: XCTestCase {
    /// A burst bigger than any small cap (e.g. TCP catching up after Wi-Fi loss, or a busy
    /// consumer) must reach the decoder intact: dropping a P-frame corrupts the picture until the
    /// next keyframe, which NanoKVM may never send.
    func test_burstIsDeliveredWithoutDroppingFrames() async throws {
        let stream: AsyncThrowingStream<Int, Error> = H264StreamBuffering.makeStream { continuation in
            for index in 0..<500 { continuation.yield(index) }
            continuation.finish()
        }

        var received: [Int] = []
        for try await value in stream { received.append(value) }

        XCTAssertEqual(received, Array(0..<500))
    }
}
