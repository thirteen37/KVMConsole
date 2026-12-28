#if os(macOS)
import AppKit
#endif
import SwiftUI

/// The HDMI signal, as a symbol: a toolbar at the window's minimum width has no room for words,
/// and cut them short. The host's power is on `HostPowerLabel`.
public struct HostStatusIndicators: View {
    private let status: KVMHostStatus?
    private let isActive: Bool

    public init(status: KVMHostStatus?, isActive: Bool) {
        self.status = status
        self.isActive = isActive
    }

    public var body: some View {
        Image(systemName: hdmiSymbol)
            .foregroundStyle(hdmiStyle)
            .font(.callout)
            .help(hdmiTooltip)
            .accessibilityLabel(hdmiTooltip)
    }

    private var hdmiSymbol: String {
        switch status?.hdmiSignal {
        case .some(true): return "display"
        case .some(false): return "display.trianglebadge.exclamationmark"
        case .none: return "display"
        }
    }

    private var hdmiStyle: AnyShapeStyle {
        guard isActive else { return AnyShapeStyle(HierarchicalShapeStyle.tertiary) }
        switch status?.hdmiSignal {
        case .some(true): return AnyShapeStyle(Color.green)
        case .some(false): return AnyShapeStyle(HierarchicalShapeStyle.secondary)
        case .none: return AnyShapeStyle(HierarchicalShapeStyle.tertiary)
        }
    }

    public var hdmiTooltip: String {
        switch status?.hdmiSignal {
        case .some(true): return "HDMI: Signal detected"
        case .some(false): return "HDMI: No signal"
        case .none: return "HDMI: Unknown"
        }
    }
}

/// The power menu's label: the host's power state, green while on.
public struct HostPowerLabel: View {
    private let status: KVMHostStatus?

    public init(status: KVMHostStatus?, isActive: Bool) {
        self.status = isActive ? status : nil
    }

    public var body: some View {
        Label {
            Text(status.powerDescription)
        } icon: {
            switch status?.atxPower {
            case .on: onImage
            case .off: Image(systemName: "power.circle")
            case nil: Image(systemName: "power")
            }
        }
        .labelStyle(.iconOnly)
    }

    private var onImage: some View {
        #if os(macOS)
        // A toolbar menu draws its label's symbols in one colour; an image that isn't a template keeps its own.
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(.init(paletteColors: [.white, .systemGreen]))
        let image = NSImage(systemSymbolName: "power.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        image.isTemplate = false
        return Image(nsImage: image).renderingMode(.original)
        #else
        return Image(systemName: "power.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .green)
        #endif
    }
}

extension KVMHostStatus? {
    public var powerDescription: String {
        switch self?.atxPower {
        case .on: return "Host power: On"
        case .off: return "Host power: Off"
        case nil: return "Host power: Unknown"
        }
    }
}
