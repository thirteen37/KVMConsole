import SwiftUI

/// Dims the last frame while an automatic reconnect is in flight, so a frozen picture reads as
/// "waiting" rather than as a live screen. A SwiftUI overlay rather than a desaturation filter:
/// the video is a platform layer that SwiftUI colour effects don't reach, and iPadOS has no
/// Core Animation layer filters.
public struct StaleFrameOverlay: View {
    public init() {}

    public var body: some View {
        ZStack {
            Color.black.opacity(0.45)
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting…")
                    .font(.callout)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
