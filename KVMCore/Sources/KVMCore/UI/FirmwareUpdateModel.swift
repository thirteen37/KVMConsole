import Foundation

/// Where a device's firmware check or update stands.
public enum FirmwareUpdateStatus: Equatable, Sendable {
    case checking
    case available(KVMFirmwareVersions)
    case upToDate(KVMFirmwareVersions)
    case installing(KVMFirmwareVersions)
    /// The device took the update and is restarting.
    case restarting
    /// The device answered again after restarting, with these versions.
    case finished(KVMFirmwareVersions)
    case failed(String)
}

public enum FirmwareUpdateError: Error, LocalizedError {
    case noSavedPassword
    case unsupported

    public var errorDescription: String? {
        switch self {
        case .noSavedPassword: return "No password is saved for this device. Connect once, or add it in Edit, then check again."
        case .unsupported: return "This kind of device can't update its firmware from here."
        }
    }
}

/// Firmware checks and updates for the saved devices, run from the Connections list. Each check
/// logs in on its own with the saved password, so no viewer has to be open.
@MainActor
public final class FirmwareUpdateModel: ObservableObject {
    public typealias Connect = @MainActor @Sendable (Device) async throws -> any KVMFirmwareUpdater

    @Published public private(set) var statuses: [Device.ID: FirmwareUpdateStatus] = [:]
    /// The device whose firmware sheet is open.
    @Published public var presentedDeviceID: Device.ID?

    /// Wait between attempts to reach the device while it restarts after an update.
    var restartPollInterval: Duration = .seconds(15)
    private static let restartTimeout: Duration = .seconds(15 * 60)

    private let connect: Connect
    private var tasks: [Device.ID: Task<Void, Never>] = [:]

    public convenience init(passwordStore: PasswordStore = KeychainPasswordStore()) {
        self.init(connect: { device in try await Self.logIn(to: device, passwordStore: passwordStore) })
    }

    init(connect: @escaping Connect) {
        self.connect = connect
    }

    public func status(for device: Device) -> FirmwareUpdateStatus? {
        statuses[device.id]
    }

    /// Checks each device that can update and hasn't been checked yet. Nothing is shown unless an
    /// update turns up; an unreachable device or one with no saved password is skipped quietly.
    public func checkInBackground(_ devices: [Device]) {
        for device in devices where device.kvmType.supportsFirmwareUpdate
            && statuses[device.id] == nil && tasks[device.id] == nil {
            run(device) { model in
                do {
                    model.statuses[device.id] = try await model.check(device)
                } catch {
                    model.statuses[device.id] = nil
                }
            }
        }
    }

    /// Opens the device's firmware sheet and checks it.
    public func check(_ device: Device) {
        presentedDeviceID = device.id
        guard !isBusy(device) else { return }
        statuses[device.id] = .checking
        run(device) { model in
            do {
                model.statuses[device.id] = try await model.check(device)
            } catch {
                model.statuses[device.id] = .failed(error.localizedDescription)
            }
        }
    }

    /// Opens the firmware sheet on what is already known, as the row's badge does.
    public func present(_ device: Device) {
        presentedDeviceID = device.id
    }

    public func install(_ device: Device) {
        guard case .available(let versions) = statuses[device.id] else { return }
        statuses[device.id] = .installing(versions)
        run(device) { model in
            do {
                let updater = try await model.connect(device)
                defer { Task { await updater.close() } }
                try await updater.installFirmwareUpdate()
            } catch {
                model.statuses[device.id] = .failed(error.localizedDescription)
                return
            }
            model.statuses[device.id] = .restarting
            model.statuses[device.id] = await model.waitForRestart(of: device)
        }
    }

    /// Hides the sheet. Whatever was under way carries on, and the row shows it.
    public func dismiss() {
        presentedDeviceID = nil
    }

    public func isBusy(_ device: Device) -> Bool {
        switch statuses[device.id] {
        case .checking, .installing, .restarting: return true
        default: return false
        }
    }

    // MARK: - Private

    private func run(_ device: Device, _ work: @escaping @MainActor (FirmwareUpdateModel) async -> Void) {
        tasks[device.id] = Task { [weak self] in
            guard let self else { return }
            await work(self)
            self.tasks[device.id] = nil
        }
    }

    private func check(_ device: Device) async throws -> FirmwareUpdateStatus {
        let updater = try await connect(device)
        defer { Task { await updater.close() } }
        let versions = try await updater.firmwareVersions()
        return versions.updateAvailable ? .available(versions) : .upToDate(versions)
    }

    // ponytail: fixed-interval polling; the device sends no "back up" signal to wait on.
    private func waitForRestart(of device: Device) async -> FirmwareUpdateStatus {
        let deadline = ContinuousClock.now + Self.restartTimeout
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: restartPollInterval)
            if let updater = try? await connect(device) {
                defer { Task { await updater.close() } }
                if let versions = try? await updater.firmwareVersions() {
                    return .finished(versions)
                }
            }
        }
        return .failed("\(device.name) hasn't come back after 15 minutes. Check it in its web interface.")
    }

    private static func logIn(to device: Device, passwordStore: PasswordStore) async throws -> any KVMFirmwareUpdater {
        let account = KeychainPasswordAccount(
            scheme: device.scheme, host: device.host, port: device.port, username: device.username
        ).rawValue
        guard let password = try passwordStore.password(for: account), !password.isEmpty else {
            throw FirmwareUpdateError.noSavedPassword
        }
        switch device.kvmType {
        case .nanoKVMLite:
            let client = NanoKVMClient(device: device)
            try await client.login(password: password)
            return client
        case .comet:
            let client = GLKVMClient(device: device)
            do {
                try await client.login(password: password)
            } catch {
                await client.close()
                throw error
            }
            return client
        case .nanoKVMUSB, .appleScreenSharing, .vnc:
            throw FirmwareUpdateError.unsupported
        }
    }
}
