import KVMCore
import SwiftUI

struct LocalCursorView: View {
    let isVisible: Bool
    let videoSize: CGSize?
    @ObservedObject var zoom: ViewerZoomState

    private let cursorSize = CGSize(width: 14.6, height: 24)

    var body: some View {
        GeometryReader { proxy in
            if isVisible, let cursor = zoom.cursorNormalized {
                let point = cursorPoint(cursor, in: proxy.size)
                ZStack(alignment: .topLeading) {
                    CursorArrowShape()
                        .stroke(Color.black.opacity(0.85), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
                    CursorArrowShape()
                        .fill(Color.white)
                    CursorArrowShape()
                        .stroke(Color.white.opacity(0.9), lineWidth: 1)
                }
                .frame(width: cursorSize.width, height: cursorSize.height)
                // One shadow for the whole arrow; otherwise each layer casts its own onto the fill.
                .compositingGroup()
                .offset(x: point.x, y: point.y)
                .shadow(color: Color.black.opacity(0.45), radius: 1, x: 0, y: 1)
            }
        }
    }

    private func cursorPoint(_ cursor: CGPoint, in size: CGSize) -> CGPoint {
        let bounds = CGRect(origin: .zero, size: size)
        let baseRect = MouseCoordinateMapper.aspectFitRect(for: videoSize, in: bounds)
        let effectiveRect = zoom.effectiveVideoRect(in: bounds, baseRect: baseRect)
        return CGPoint(
            x: effectiveRect.minX + cursor.x * effectiveRect.width,
            y: effectiveRect.minY + cursor.y * effectiveRect.height
        )
    }
}

/// The standard arrow pointer, tip at the top left. Its head is symmetric about the tail,
/// which leans 22.5° so the left edge is upright.
private struct CursorArrowShape: Shape {
    private static let designSize = CGSize(width: 11.31, height: 18.61)
    private static let points = [
        CGPoint(x: 0, y: 0),
        CGPoint(x: 0, y: 16),
        CGPoint(x: 3.74, y: 12.42),
        CGPoint(x: 6.30, y: 18.61),
        CGPoint(x: 8.70, y: 17.61),
        CGPoint(x: 6.14, y: 11.42),
        CGPoint(x: 11.31, y: 11.31),
    ]

    func path(in rect: CGRect) -> Path {
        // One scale for both axes: stretching the arrow to fit is what makes it look lopsided.
        let scale = min(rect.width / Self.designSize.width, rect.height / Self.designSize.height)
        var path = Path()
        path.addLines(Self.points.map {
            CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale)
        })
        path.closeSubpath()
        return path
    }
}
