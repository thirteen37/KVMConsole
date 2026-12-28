@testable import KVMCore
import XCTest

@MainActor
final class ViewerViewModelAppleModeTests: XCTestCase {
    func test_changingTheModeReachesTheSessionAndTheSavedDevice() {
        var saved: [Device.AppleScreenSharingMode] = []
        let model = makeModel(mode: .automatic) { saved.append($1) }
        XCTAssertTrue(model.carriesSound)

        model.appleMode = .standard

        XCTAssertEqual(model.device.appleScreenSharingMode, .standard)
        XCTAssertFalse(model.carriesSound)
        XCTAssertEqual(saved, [.standard])
        XCTAssertFalse(model.isStreaming, "a disconnected viewer stays disconnected")

        model.appleMode = .standard
        XCTAssertEqual(saved, [.standard], "picking the same mode changes nothing")
    }

    func test_theChosenModeShowsUntilOneIsRunning() {
        let model = makeModel(mode: .automatic)
        XCTAssertEqual(model.displayedAppleMode, .automatic)
        model.state = .streaming
        XCTAssertEqual(model.displayedAppleMode, .highPerformance)
        model.state = .disconnected
        XCTAssertEqual(model.displayedAppleMode, .automatic)
    }

    /// With no saved password the viewer waits at its prompt, so nothing reaches the network.
    private func makeModel(
        mode: Device.AppleScreenSharingMode,
        onChange: ((Device.ID, Device.AppleScreenSharingMode) -> Void)? = nil
    ) -> ViewerViewModel {
        ViewerViewModel(
            device: Device(
                name: "Test", host: "127.0.0.1", port: 5900,
                kvmType: .appleScreenSharing, appleScreenSharingMode: mode
            ),
            passwordStore: StubPasswordStore(),
            onAppleModeChange: onChange
        )
    }
}
