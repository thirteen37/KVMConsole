import SwiftUI

/// A viewer's Apple Screen Sharing mode for the toolbar: an icon for the mode running, and a
/// menu that names the modes beside their icons.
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
            Label(model.displayedAppleMode.displayName, systemImage: model.displayedAppleMode.symbol)
                .labelStyle(.iconOnly)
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
                Label(mode.displayName, systemImage: mode.symbol).tag(mode)
            }
        }
    }
}

extension Device.AppleScreenSharingMode {
    var symbol: String {
        switch self {
        case .automatic: return "wand.and.stars"
        case .highPerformance: return "bolt.fill"
        case .standard: return "display"
        }
    }
}
