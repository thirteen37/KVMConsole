import KVMCore
import SwiftUI

/// Whether the viewer's toolbar is out. A pure function so the rules are unit-testable.
enum ViewerToolbarPolicy {
    /// It is out of the way while there is a picture, unless asked for. Without one it stays:
    /// it holds the state, Reconnect and an iPhone's only way back to the list.
    static func isShown(hasPicture: Bool, isRequested: Bool) -> Bool {
        !hasPicture || isRequested
    }
}

/// The viewer's navigation stack. Passes down the top safe area without the toolbar's share,
/// which the views inside can't tell apart.
struct ViewerNavigationStack<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var topInset: CGFloat = 0

    /// iOS takes taps along the screen's top edge for itself (measured: 12 points down never
    /// arrive, 16 do). An iPhone in landscape has no safe area there to keep the picture clear.
    private static var systemTapHeight: CGFloat { DeviceIdiom.isPhone ? 16 : 0 }

    var body: some View {
        NavigationStack { content }
            .environment(\.viewerTopInset, topInset)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: {
                topInset = max($0, Self.systemTapHeight)
            }
    }
}

extension EnvironmentValues {
    /// The top safe area outside the viewer's navigation stack: the status bar or the camera.
    @Entry var viewerTopInset: CGFloat = 0
}

/// What is left of the toolbar while it is hidden.
struct ShowToolbarButton: View {
    let action: () -> Void

    /// An iPhone's goes in the corner, beside the picture in landscape. An iPad's picture can
    /// fill the window, so its button is a slim tab clear of the corners' menus and buttons.
    static var alignment: Alignment { DeviceIdiom.isPhone ? .topTrailing : .top }
    static var inset: CGFloat { DeviceIdiom.isPhone ? 8 : 2 }
    static var size: CGSize {
        DeviceIdiom.isPhone
            ? CGSize(width: 48, height: ModifierKeyBar.height)
            : CGSize(width: 64, height: 28)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: DeviceIdiom.isPhone ? "chevron.down" : "chevron.compact.down")
                .font(.system(size: 20))
                .frame(width: Self.size.width, height: Self.size.height)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel("Show Toolbar")
    }
}
