@testable import KVMCore
import XCTest

/// App Nap throttled the app's sockets and timers once its windows sat unwatched, and streams
/// froze. A viewer keeps the app out of App Nap while it connects or streams.
@MainActor
final class ViewerViewModelActivityTests: XCTestCase {
    func test_theViewerHoldsOffAppNapWhileConnectingOrStreaming() {
        let session = MockKVMSession()
        let model = ViewerViewModel(
            device: Device(name: "Test", host: "127.0.0.1", kvmType: .nanoKVMUSB),
            passwordStore: StubPasswordStore(),
            session: session
        )
        session.onStateChange?(.connecting)
        XCTAssertTrue(model.holdsOffAppNap)
        session.onStateChange?(.streaming)
        XCTAssertTrue(model.holdsOffAppNap)
        session.onStateChange?(.error("gone"))
        XCTAssertFalse(model.holdsOffAppNap)
        session.onStateChange?(.streaming)
        session.onStateChange?(.disconnected)
        XCTAssertFalse(model.holdsOffAppNap)
    }
}
