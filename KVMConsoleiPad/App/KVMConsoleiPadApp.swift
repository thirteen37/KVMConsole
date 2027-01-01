import KVMCore
import SwiftUI

@main
struct KVMConsoleiPadApp: App {
    @StateObject private var devicesStore = SavedDevicesStore()

    var body: some Scene {
        // Connections list. Connecting to a device opens a separate Viewer window
        // (ConnectionManagerView falls back to openWindow(value:) when given no
        // onConnect callback), so two devices can run side-by-side under Stage Manager.
        WindowGroup("KVM Console", id: "connections") {
            ConnectionsRootView()
                .environmentObject(devicesStore)
        }

        // One Viewer window per Device.ID. Wrapped in its own NavigationStack so the
        // viewer's toolbar renders inside the new window rather than the Connections nav.
        WindowGroup("Viewer", id: "viewer", for: Device.ID.self) { $deviceID in
            ViewerNavigationStack {
                ViewerHostView(deviceID: deviceID)
            }
            .environmentObject(devicesStore)
        }
    }
}

/// The Connections list. An iPhone has no second window to open, so there the viewer covers
/// the list instead. A cover rather than a push: iOS's swipe back works from anywhere in a
/// pushed view, and would take drags meant for the remote screen.
private struct ConnectionsRootView: View {
    @EnvironmentObject private var devicesStore: SavedDevicesStore
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var viewedDevice: Device?

    var body: some View {
        NavigationStack {
            ConnectionManagerView(onConnect: supportsMultipleWindows ? nil : { viewedDevice = $0 })
        }
        .fullScreenCover(item: $viewedDevice) { device in
            ViewerNavigationStack {
                ViewerHostView(deviceID: device.id)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                viewedDevice = nil
                            } label: {
                                Label("Close", systemImage: "xmark")
                            }
                        }
                    }
            }
            .environmentObject(devicesStore)
        }
    }
}
