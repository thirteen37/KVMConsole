import Foundation

public struct KVMFirmwareVersions: Equatable, Sendable {
    public let current: String
    public let latest: String
    public let updateAvailable: Bool

    public init(current: String, latest: String, updateAvailable: Bool) {
        self.current = current
        self.latest = latest
        self.updateAvailable = updateAvailable
    }
}

/// A device that can update its own firmware from its vendor's server.
public protocol KVMFirmwareUpdater: Sendable {
    func firmwareVersions() async throws -> KVMFirmwareVersions
    /// Returns once the device has accepted the update. It restarts straight after, dropping
    /// the session.
    func installFirmwareUpdate() async throws
    /// Releases what the client holds once it is done with.
    func close() async
}

public extension KVMFirmwareUpdater {
    func close() async {}
}
