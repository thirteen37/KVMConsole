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

    func test_backgroundCheckStaysQuietWhenTheDeviceIsUnreachable() async {
        let devices = StubDevices([nano.id: .unreachable])
        let model = makeModel(devices)

        model.checkInBackground([nano])

        await waitFor { devices.connected.contains(self.nano.id) }
        await waitFor { model.status(for: self.nano) == nil }
    }

    func test_manualCheckOpensTheSheetAndReportsErrors() async {
        let model = makeModel(StubDevices([nano.id: .unreachable]))

        model.check(nano)

        XCTAssertEqual(model.presentedDeviceID, nano.id)
        await waitFor { model.status(for: self.nano) == .failed("unreachable") }
    }

    func test_installWaitsForTheDeviceToComeBackThenReportsTheNewVersion() async {
        let devices = StubDevices([nano.id: .versions(older)])
        let model = makeModel(devices)
        model.check(nano)
        await waitFor { model.status(for: self.nano) == .available(self.older) }

        devices.onInstall = { devices.replies[self.nano.id] = .unreachable }
        model.install(nano)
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

        await waitFor { model.status(for: self.nano) == .failed("bad signature") }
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
    enum Reply { case versions(KVMFirmwareVersions), unreachable }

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
        guard case .versions(let versions)? = replies[device.id] else {
            throw GLKVMError.firmware("unreachable")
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
    let versions: KVMFirmwareVersions
    let install: @MainActor @Sendable () async throws -> Void

    func firmwareVersions() async throws -> KVMFirmwareVersions { versions }
    func installFirmwareUpdate() async throws { try await install() }
}
