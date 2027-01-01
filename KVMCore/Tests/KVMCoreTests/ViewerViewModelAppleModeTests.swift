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

    func test_onlyHighPerformanceStartsZoomed() {
        for (mode, scale) in [(Device.AppleScreenSharingMode.highPerformance, 2.0), (.standard, 1.0)] {
            let session = RFBSession(profile: .apple(mode), passwordStore: StubPasswordStore())
            let model = makeModel(mode: mode, session: session, highPerformanceZoom: 2)

            session.onVideoSize?(CGSize(width: 1600, height: 1560))
            XCTAssertEqual(model.zoom.scale, scale)

            // The Mac resizing its display, as on turning the phone.
            model.zoom.setScale(1.5)
            session.onVideoSize?(CGSize(width: 1748, height: 1200))
            XCTAssertEqual(model.zoom.scale, 1.5)
        }
    }

    /// With no saved password the viewer waits at its prompt, so nothing reaches the network.
    private func makeModel(
        mode: Device.AppleScreenSharingMode,
        session: RFBSession? = nil,
        highPerformanceZoom: CGFloat = 1,
        onChange: ((Device.ID, Device.AppleScreenSharingMode) -> Void)? = nil
    ) -> ViewerViewModel {
        ViewerViewModel(
            device: Device(
                name: "Test", host: "127.0.0.1", port: 5900,
                kvmType: .appleScreenSharing, appleScreenSharingMode: mode
            ),
            passwordStore: StubPasswordStore(),
            session: session,
            highPerformanceZoom: highPerformanceZoom,
            onAppleModeChange: onChange
        )
    }
}
