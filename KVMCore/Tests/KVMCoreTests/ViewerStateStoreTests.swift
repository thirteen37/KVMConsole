@testable import KVMCore
import XCTest

@MainActor
final class ViewerStateStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "ViewerStateStoreTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func test_newDeviceStartsWithTheDefaults() {
        let model = makeModel(for: makeDevice())

        XCTAssertTrue(model.isKeyboardCaptureEnabled)
        XCTAssertTrue(model.isMouseCaptureEnabled)
        XCTAssertTrue(model.isScrollInverted)
        XCTAssertTrue(model.showsLocalCursor)
        XCTAssertFalse(model.isSoundMuted)
        XCTAssertNil(model.windowFrame)
        XCTAssertFalse(model.reopensInFullscreen)
    }

    func test_reopenedViewerKeepsItsState() {
        let device = makeDevice()
        let model = makeModel(for: device)
        model.isKeyboardCaptureEnabled = false
        model.isMouseCaptureEnabled = false
        model.isScrollInverted = false
        model.showsLocalCursor = false
        model.isSoundMuted = true
        model.windowFrame = "10 20 1000 700 0 0 1920 1080 "
        model.reopensInFullscreen = true

        let reopened = makeModel(for: device)

        XCTAssertFalse(reopened.isKeyboardCaptureEnabled)
        XCTAssertFalse(reopened.isMouseCaptureEnabled)
        XCTAssertFalse(reopened.isScrollInverted)
        XCTAssertFalse(reopened.showsLocalCursor)
        XCTAssertTrue(reopened.isSoundMuted)
        XCTAssertEqual(reopened.windowFrame, "10 20 1000 700 0 0 1920 1080 ")
        XCTAssertTrue(reopened.reopensInFullscreen)
    }

    func test_devicesDoNotShareState() {
        makeModel(for: makeDevice()).isScrollInverted = false

        XCTAssertTrue(makeModel(for: makeDevice()).isScrollInverted)
    }

    func test_tripleEscapeIsNotRemembered() {
        let device = makeDevice()
        let model = makeModel(for: device)
        model.handleTripleEscape()
        XCTAssertFalse(model.isKeyboardCaptureEnabled)
        model.isScrollInverted = false

        let reopened = makeModel(for: device)

        XCTAssertTrue(reopened.isKeyboardCaptureEnabled)
        XCTAssertTrue(reopened.isMouseCaptureEnabled)
        XCTAssertFalse(reopened.isScrollInverted)
    }

    func test_formerAppWideLocalCursorSettingCarriesOver() {
        defaults.set(false, forKey: "showsLocalCursor")
        let device = makeDevice()
        let model = makeModel(for: device)
        XCTAssertFalse(model.showsLocalCursor)

        model.showsLocalCursor = true

        XCTAssertTrue(makeModel(for: device).showsLocalCursor)
    }

    func test_deletingADeviceForgetsItsState() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        defer { try? FileManager.default.removeItem(at: directory) }
        let states = ViewerStateStore(defaults: defaults)
        let store = SavedDevicesStore(
            storeURL: directory.appendingPathComponent("devices.json"),
            passwordStore: StubPasswordStore(),
            viewerStates: states
        )
        let device = makeDevice()
        store.add(device)
        makeModel(for: device).isScrollInverted = false
        XCTAssertEqual(states.state(for: device.id).isScrollInverted, false)

        store.delete(device)

        XCTAssertEqual(states.state(for: device.id), ViewerState())
    }

    private func makeDevice() -> Device {
        Device(name: "Test", host: "127.0.0.1", kvmType: .nanoKVMUSB)
    }

    private func makeModel(for device: Device) -> ViewerViewModel {
        ViewerViewModel(
            device: device,
            passwordStore: StubPasswordStore(),
            viewerStates: ViewerStateStore(defaults: defaults),
            session: MockKVMSession()
        )
    }
}
