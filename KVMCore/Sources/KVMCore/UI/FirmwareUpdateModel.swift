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

    /// Checks each device that can update and hasn't been checked yet, without opening the sheet.
    /// The row shows the outcome: a badge for an update, a warning for a check that failed.
    public func checkInBackground(_ devices: [Device]) {
        for device in devices where device.kvmType.supportsFirmwareUpdate
            && statuses[device.id] == nil && tasks[device.id] == nil {
            startCheck(device)
        }
    }

    /// Opens the device's firmware sheet and checks it.
    public func check(_ device: Device) {
        presentedDeviceID = device.id
        guard !isBusy(device) else { return }
        statuses[device.id] = .checking
        startCheck(device)
    }

    /// Opens the firmware sheet on what is already known, as the row's badge does.
    public func present(_ device: Device) {
        presentedDeviceID = device.id
    }

    /// Starts the update and closes the sheet, so the other devices stay usable while it runs;
    /// the row shows a spinner, then a warning if it fails.
    public func install(_ device: Device) {
        guard case .available(let versions) = statuses[device.id] else { return }
        statuses[device.id] = .installing(versions)
        presentedDeviceID = nil
        run(device) { model in
            let updater: any KVMFirmwareUpdater
            do {
                updater = try await model.connect(device)
            } catch {
                model.statuses[device.id] = Self.loginFailed(device, error)
                return
            }
            defer { Task { await updater.close() } }
            do {
                try await updater.installFirmwareUpdate()
            } catch {
                model.statuses[device.id] = .failed("\(device.name) couldn't install the update: \(error.localizedDescription)")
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

    private func startCheck(_ device: Device) {
        run(device) { model in
            model.statuses[device.id] = await model.check(device)
        }
    }

    /// Each failure names the step it happened in: a bare "timed out" can't tell an unreachable
    /// device from one that can't reach its vendor's update server.
    private func check(_ device: Device) async -> FirmwareUpdateStatus {
        let updater: any KVMFirmwareUpdater
        do {
            updater = try await connect(device)
        } catch {
            return Self.loginFailed(device, error)
        }
        defer { Task { await updater.close() } }
        do {
            let versions = try await updater.firmwareVersions()
            return versions.updateAvailable ? .available(versions) : .upToDate(versions)
        } catch let error as URLError where error.code == .timedOut {
            return .failed("\(device.name) didn't answer the update check in time. It asks \(Self.vendor(of: device))'s update server, so make sure it can reach the internet.")
        } catch {
            return .failed("\(device.name) couldn't check for updates: \(error.localizedDescription)")
        }
    }

    private static func loginFailed(_ device: Device, _ error: Error) -> FirmwareUpdateStatus {
        .failed("Couldn't log in to \(device.name): \(error.localizedDescription)")
    }

    private static func vendor(of device: Device) -> String {
        device.kvmType == .comet ? "GL.iNet" : "Sipeed"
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
