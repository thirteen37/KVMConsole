import Foundation

/// How a device's viewer was last left. `nil` means never changed, so the default applies.
public struct ViewerState: Codable, Equatable, Sendable {
    public var isKeyboardCaptureEnabled: Bool?
    public var isMouseCaptureEnabled: Bool?
    public var isScrollInverted: Bool?
    public var isSoundMuted: Bool?
    public var showsLocalCursor: Bool?
    /// The macOS window's `frameDescriptor`, which also names the screen it was on.
    public var windowFrame: String?
    public var isFullscreen: Bool?

    public init() {}
}

/// Remembers each device's `ViewerState` on this machine. Kept out of `Device`, whose copy in
/// the device editor would put back old values when saved.
public struct ViewerStateStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func state(for id: Device.ID) -> ViewerState {
        var state = defaults.data(forKey: key(for: id))
            .flatMap { try? JSONDecoder().decode(ViewerState.self, from: $0) } ?? ViewerState()
        if state.showsLocalCursor == nil {
            // One app-wide setting before it was remembered per device.
            state.showsLocalCursor = defaults.object(forKey: "showsLocalCursor") as? Bool
        }
        return state
    }

    public func save(_ state: ViewerState, for id: Device.ID) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: key(for: id))
    }

    public func removeState(for id: Device.ID) {
        defaults.removeObject(forKey: key(for: id))
    }

    private func key(for id: Device.ID) -> String {
        "viewerState.\(id.uuidString)"
    }
}
