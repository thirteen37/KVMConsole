import SwiftUI

/// A viewer's Apple Screen Sharing mode for the toolbar: shows the mode running, and changes it.
public struct AppleModeMenu: View {
    @ObservedObject private var model: ViewerViewModel

    public init(model: ViewerViewModel) {
        self.model = model
    }

    public var body: some View {
        Menu {
            AppleModePicker(model: model)
                .pickerStyle(.inline)
        } label: {
            Text(model.displayedAppleMode.displayName)
        }
        .help(help)
        .accessibilityLabel("Mode: \(model.displayedAppleMode.displayName)")
    }

    private var help: String {
        let running = model.displayedAppleMode.displayName
        return model.appleMode == .automatic && model.displayedAppleMode != .automatic
            ? "Screen Sharing mode: Automatic, now running in \(running)"
            : "Screen Sharing mode: \(running)"
    }
}

public struct AppleModePicker: View {
    @ObservedObject private var model: ViewerViewModel

    public init(model: ViewerViewModel) {
        self.model = model
    }

    public var body: some View {
        Picker("Mode", selection: $model.appleMode) {
            ForEach(Device.AppleScreenSharingMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
    }
}
