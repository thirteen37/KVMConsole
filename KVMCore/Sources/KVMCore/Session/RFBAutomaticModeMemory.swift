import Foundation

/// Which devices Automatic gave way to Standard on lately. Kept for the app's run only:
/// the next launch may be on another link.
struct RFBAutomaticModeMemory {
    static let span: Duration = .seconds(30 * 60)

    private var fellBack: [UUID: ContinuousClock.Instant] = [:]

    mutating func fellBack(_ device: UUID, at now: ContinuousClock.Instant = .now) {
        fellBack[device] = now
    }

    func fellBackRecently(_ device: UUID, at now: ContinuousClock.Instant = .now) -> Bool {
        retryAt(device).map { now < $0 } ?? false
    }

    /// When the device's fallback is forgotten, and High Performance may be tried again.
    func retryAt(_ device: UUID) -> ContinuousClock.Instant? {
        fellBack[device].map { $0 + Self.span }
    }
}
