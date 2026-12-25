@testable import KVMCore
import XCTest

@MainActor
final class FirmwareUpdateModelTests: XCTestCase {
    private let nano = Device(name: "Nano", host: "nano.local", kvmType: .nanoKVMLite)
    private let comet = Device(name: "Comet", host: "comet.local", scheme: .https, kvmType: .comet)
    private let vnc = Device(name: "Mac", host: "mac.local", kvmType: .vnc)
    private let older = KVMFirmwareVersions(current: "2.2.9", latest: "2.2.10", updateAvailable: true)
    private let current = KVMFirmwareVersions(current: "2.2.10", latest: "2.2.10", updateAvailable: false)

    func test_backgroundCheckFlagsDevicesWithAnUpdateAndSkipsOthers() async {
        let devices = StubDevices([nano.id: .versions(older), comet.id: .versions(current)])
        let model = makeModel(devices)

        model.checkInBackground([nano, comet, vnc])

        await waitFor { model.status(for: self.nano) == .available(self.older) }
        await waitFor { model.status(for: self.comet) == .upToDate(self.current) }
        XCTAssertNil(model.status(for: vnc))
        XCTAssertFalse(devices.connected.contains(vnc.id), "VNC has no firmware to check")
        XCTAssertNil(model.presentedDeviceID, "a background check never opens the sheet")
    }

    func test_backgroundCheckKeepsTheErrorForTheRowWithoutOpeningTheSheet() async {
        let model = makeModel(StubDevices([nano.id: .unreachable]))

        model.checkInBackground([nano])

        await waitFor { model.status(for: self.nano) == .failed("Couldn't log in to Nano: unreachable") }
        XCTAssertNil(model.presentedDeviceID)
    }

    func test_manualCheckOpensTheSheetAndReportsErrors() async {
        let model = makeModel(StubDevices([nano.id: .unreachable]))

        model.check(nano)

        XCTAssertEqual(model.presentedDeviceID, nano.id)
        await waitFor { model.status(for: self.nano) == .failed("Couldn't log in to Nano: unreachable") }
    }

    /// The device asks its vendor's server, so a timeout there usually means it has no internet.
    func test_aVersionCheckThatTimesOutPointsAtTheDevicesInternetAccess() async {
        let model = makeModel(StubDevices([nano.id: .checkFails(URLError(.timedOut))]))

        model.check(nano)

        await waitFor {
            model.status(for: self.nano) == .failed(
                "Nano didn't answer the update check in time. It asks Sipeed's update server, so make sure it can reach the internet."
            )
        }
    }

    func test_installWaitsForTheDeviceToComeBackThenReportsTheNewVersion() async {
        let devices = StubDevices([nano.id: .versions(older)])
        let model = makeModel(devices)
        model.check(nano)
        await waitFor { model.status(for: self.nano) == .available(self.older) }

        devices.onInstall = { devices.replies[self.nano.id] = .unreachable }
        model.install(nano)
        XCTAssertNil(model.presentedDeviceID, "the sheet closes so other devices stay usable; the row shows progress")
        await waitFor { model.status(for: self.nano) == .restarting }
        devices.replies[nano.id] = .versions(current)

        await waitFor { model.status(for: self.nano) == .finished(self.current) }
        XCTAssertEqual(devices.installs, [nano.id])
    }

    func test_installReportsARejectedUpdate() async {
        let devices = StubDevices([nano.id: .versions(older)])
        devices.installError = GLKVMError.firmware("bad signature")
        let model = makeModel(devices)
        model.check(nano)
        await waitFor { model.status(for: self.nano) == .available(self.older) }

        model.install(nano)

        await waitFor { model.status(for: self.nano) == .failed("Nano couldn't install the update: bad signature") }
    }

    func test_dismissHidesTheSheetButKeepsTheResult() async {
        let model = makeModel(StubDevices([nano.id: .versions(older)]))
        model.check(nano)
        await waitFor { model.status(for: self.nano) == .available(self.older) }

        model.dismiss()

        XCTAssertNil(model.presentedDeviceID)
        XCTAssertEqual(model.status(for: nano), .available(older), "the badge stays so the update can be found later")
    }

    private func makeModel(_ devices: StubDevices) -> FirmwareUpdateModel {
        let model = FirmwareUpdateModel(connect: { device in try await devices.connect(device) })
        model.restartPollInterval = .milliseconds(10)
        return model
    }

    private func waitFor(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition never held", file: file, line: line)
    }
}

/// Stands in for the devices on the network: each answers with versions or is unreachable.
@MainActor
private final class StubDevices {
    enum Reply { case versions(KVMFirmwareVersions), checkFails(Error), unreachable }

    var replies: [Device.ID: Reply]
    var installError: Error?
    var onInstall: (() -> Void)?
    private(set) var connected: [Device.ID] = []
    private(set) var installs: [Device.ID] = []

    init(_ replies: [Device.ID: Reply]) {
        self.replies = replies
    }

    func connect(_ device: Device) async throws -> KVMFirmwareUpdater {
        connected.append(device.id)
        let versions: Result<KVMFirmwareVersions, Error>
        switch replies[device.id] {
        case .versions(let found)?: versions = .success(found)
        case .checkFails(let error)?: versions = .failure(error)
        case .unreachable?, nil: throw GLKVMError.firmware("unreachable")
        }
        return StubUpdater(versions: versions) { [weak self] in
            guard let self else { return }
            if let error = self.installError { throw error }
            self.installs.append(device.id)
            self.onInstall?()
        }
    }
}

private struct StubUpdater: KVMFirmwareUpdater {
    let versions: Result<KVMFirmwareVersions, Error>
    let install: @MainActor @Sendable () async throws -> Void

    func firmwareVersions() async throws -> KVMFirmwareVersions { try versions.get() }
    func installFirmwareUpdate() async throws { try await install() }
}
