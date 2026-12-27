import Combine
import GameController

/// Tracks whether a hardware keyboard is currently attached to the device.
///
/// The on-screen modifier-key bar exists so that touch/on-screen-keyboard users
/// can send Ctrl/Alt/Cmd/etc. When a physical keyboard is connected those keys
/// are already available, so the bar is redundant and the viewer hides it.
@MainActor
final class PhysicalKeyboardObserver: ObservableObject {
    @Published private(set) var isConnected: Bool

    // `nonisolated(unsafe)`: this @MainActor class's deinit is nonisolated and must
    // remove its observers; deinit has exclusive access, so the unchecked access is safe.
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    init() {
        isConnected = GCKeyboard.coalesced != nil

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .GCKeyboardDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isConnected = true }
        })
        observers.append(center.addObserver(
            forName: .GCKeyboardDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // A disconnect notification can fire while another keyboard is still
            // attached, so re-read the coalesced keyboard rather than assuming none.
            MainActor.assumeIsolated { self?.isConnected = GCKeyboard.coalesced != nil }
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// What sits at the bottom of the viewer. A pure function so the rules are unit-testable
/// without a live `GCKeyboard`.
enum KeyboardBarMode: Equatable {
    case hidden
    /// The keyboard is hidden: only the button that shows it.
    case showButton
    /// The keyboard is up: the full key bar above it.
    case keys

    static func resolve(
        canSendKeys: Bool,
        keyboardShown: Bool,
        physicalKeyboardConnected: Bool
    ) -> KeyboardBarMode {
        guard canSendKeys, !physicalKeyboardConnected else { return .hidden }
        return keyboardShown ? .keys : .showButton
    }
}
