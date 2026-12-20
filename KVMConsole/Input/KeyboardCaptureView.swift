import AppKit
import KVMCore
import SwiftUI

struct KeyboardCaptureView: NSViewRepresentable {
    let isKeyboardEnabled: Bool
    let isMouseEnabled: Bool
    /// Cursor shown over the video while the mouse is forwarded; `nil` hides it.
    let localCursor: NSCursor?
    let isScrollInverted: Bool
    let allowsKeyRepeat: Bool
    let videoSize: CGSize?
    let zoom: ViewerZoomState
    let onKeyboardReport: @MainActor (HIDKeyboardReport) -> Void
    let onMouseReport: @MainActor (HIDMouseAbsoluteReport) -> Void

    func makeNSView(context: Context) -> CaptureNSView {
        let view = CaptureNSView()
        view.onKeyboardReport = onKeyboardReport
        view.onMouseReport = onMouseReport
        view.localCursor = localCursor
        view.setKeyboardEnabled(isKeyboardEnabled)
        view.setMouseEnabled(isMouseEnabled)
        view.isScrollInverted = isScrollInverted
        view.allowsKeyRepeat = allowsKeyRepeat
        view.videoSize = videoSize
        view.zoom = zoom
        return view
    }

    func updateNSView(_ nsView: CaptureNSView, context: Context) {
        nsView.onKeyboardReport = onKeyboardReport
        nsView.onMouseReport = onMouseReport
        nsView.localCursor = localCursor
        nsView.setKeyboardEnabled(isKeyboardEnabled)
        nsView.setMouseEnabled(isMouseEnabled)
        nsView.isScrollInverted = isScrollInverted
        nsView.allowsKeyRepeat = allowsKeyRepeat
        nsView.videoSize = videoSize
        nsView.zoom = zoom
    }
}

final class CaptureNSView: NSView {
    private(set) var isKeyboardEnabled = false
    private(set) var isMouseEnabled = false
    var localCursor: NSCursor? {
        didSet {
            guard localCursor !== oldValue else { return }
            updateCursorVisibility()
        }
    }
    var isScrollInverted = true
    var allowsKeyRepeat = false
    var videoSize: CGSize?
    var zoom: ViewerZoomState?
    var onKeyboardReport: (@MainActor (HIDKeyboardReport) -> Void)?
    var onMouseReport: (@MainActor (HIDMouseAbsoluteReport) -> Void)?
    private let keyboardReportBuilder = HIDKeyboardReportBuilder()
    private let mouseReportBuilder = HIDMouseAbsoluteReportBuilder()
    private var scrollAccumulator = MouseScrollAccumulator()
    private var isMouseInside = false
    private var isCursorHidden = false
    private var savedAcceptsMouseMovedEvents: Bool?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isKeyboardEnabled || isMouseEnabled {
            window?.makeFirstResponder(self)
        }
        updateMouseMovedDelivery()
        if window == nil {
            setCursorHidden(false)
            isMouseInside = false
            savedAcceptsMouseMovedEvents = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for trackingArea in trackingAreas {
            removeTrackingArea(trackingArea)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self
        ))
    }

    func setKeyboardEnabled(_ enabled: Bool) {
        let wasEnabled = isKeyboardEnabled
        isKeyboardEnabled = enabled
        if enabled, !wasEnabled {
            requestFirstResponder()
        }
    }

    func setMouseEnabled(_ enabled: Bool) {
        let wasEnabled = isMouseEnabled
        isMouseEnabled = enabled
        updateCursorVisibility()
        updateMouseMovedDelivery()
        if enabled, !wasEnabled {
            requestFirstResponder()
        }
    }

    private func updateMouseMovedDelivery() {
        guard let window else { return }
        if isMouseEnabled {
            if savedAcceptsMouseMovedEvents == nil {
                savedAcceptsMouseMovedEvents = window.acceptsMouseMovedEvents
            }
            window.acceptsMouseMovedEvents = true
        } else if let savedAcceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = savedAcceptsMouseMovedEvents
            self.savedAcceptsMouseMovedEvents = nil
        }
    }

    private func requestFirstResponder() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        updateCursorVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        updateCursorVisibility()
    }

    private func updateCursorVisibility() {
        setCursorHidden(localCursor == nil && isMouseEnabled && isMouseInside)
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if isMouseEnabled, let localCursor {
            addCursorRect(bounds, cursor: localCursor)
        }
    }

    /// A small dot for aiming when the host's own cursor lags behind in the video.
    static let dotCursor: NSCursor = {
        // Small enough not to hide the host's cursor when the video is scaled down.
        let size = NSSize(width: 6, height: 6)
        let image = NSImage(size: size, flipped: false) { rect in
            let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            NSColor.white.withAlphaComponent(0.8).setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.6).setStroke()
            dot.lineWidth = 1
            dot.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()

    private func setCursorHidden(_ shouldHide: Bool) {
        if shouldHide && !isCursorHidden {
            NSCursor.hide()
            isCursorHidden = true
        } else if !shouldHide && isCursorHidden {
            NSCursor.unhide()
            isCursorHidden = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonDown(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonDown(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonDown(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonUp(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonUp(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard isMouseEnabled else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.buttonUp(buttonNumber: event.buttonNumber, x: point.x, y: point.y))
    }

    override func mouseMoved(with event: NSEvent) {
        emitMove(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        emitMove(for: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        emitMove(for: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        emitMove(for: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard
            isMouseEnabled,
            let wheelDelta = scrollAccumulator.notches(
                for: event.scrollingDeltaY,
                isInverted: isScrollInverted
            )
        else { return }
        let point = absolutePoint(for: event)
        emit(mouseReportBuilder.wheel(wheelDelta, x: point.x, y: point.y))
    }

    override func magnify(with event: NSEvent) {
        guard let zoom else {
            super.magnify(with: event)
            return
        }
        let factor = 1 + event.magnification
        guard factor > 0 else { return }
        let location = convert(event.locationInWindow, from: nil)
        let anchor = MouseCoordinateMapper.normalizedPoint(
            clientPoint: location,
            effectiveRect: effectiveRect()
        )
        zoom.applyPinch(factor: factor, anchorNormalized: anchor)
    }

    override func keyDown(with event: NSEvent) {
        guard
            isKeyboardEnabled,
            !event.isARepeat || allowsKeyRepeat,
            let usage = HIDKeymap.usage(for: event.keyCode)
        else {
            return
        }
        emit(keyboardReportBuilder.keyDown(usage: usage))
    }

    override func keyUp(with event: NSEvent) {
        guard isKeyboardEnabled, let usage = HIDKeymap.usage(for: event.keyCode) else {
            return
        }
        emit(keyboardReportBuilder.keyUp(usage: usage))
    }

    override func flagsChanged(with event: NSEvent) {
        guard isKeyboardEnabled, let bit = HIDKeymap.modifierBit(for: event.keyCode) else {
            return
        }
        let isPressed = HIDKeymap.isModifierPressed(keyCode: event.keyCode, in: event.modifierFlags)
        emit(keyboardReportBuilder.modifierChanged(bit: bit, isPressed: isPressed))
    }

    override func resignFirstResponder() -> Bool {
        emit(keyboardReportBuilder.reset())
        emit(mouseReportBuilder.reset())
        return super.resignFirstResponder()
    }

    // NSView responder methods always fire on the main thread; assuming the
    // MainActor isolation here keeps the call site synchronous and avoids
    // the run-loop hop that `Task { @MainActor in ... }` would impose on
    // every keystroke and mouse event.
    private func emit(_ report: HIDKeyboardReport) {
        guard let onKeyboardReport else { return }
        MainActor.assumeIsolated {
            onKeyboardReport(report)
        }
    }

    private func emit(_ report: HIDMouseAbsoluteReport) {
        guard isMouseEnabled, let onMouseReport else { return }
        MainActor.assumeIsolated {
            onMouseReport(report)
        }
    }

    private func emitMove(for event: NSEvent) {
        guard isMouseEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        let effective = effectiveRect()
        guard effective.contains(point) else { return }
        let normalized = MouseCoordinateMapper.normalizedPoint(clientPoint: point, effectiveRect: effective)
        let absolute = MouseCoordinateMapper.absolutePoint(clientPoint: point, effectiveRect: effective)
        emit(mouseReportBuilder.move(x: absolute.x, y: absolute.y))
        zoom?.cursorNormalized = normalized
        zoom?.ensureCursorVisible(cursorNormalized: normalized)
    }

    private func absolutePoint(for event: NSEvent) -> (x: UInt16, y: UInt16) {
        let point = convert(event.locationInWindow, from: nil)
        let effective = effectiveRect()
        let normalized = MouseCoordinateMapper.normalizedPoint(clientPoint: point, effectiveRect: effective)
        zoom?.cursorNormalized = normalized
        return MouseCoordinateMapper.absolutePoint(clientPoint: point, effectiveRect: effective)
    }

    private func effectiveRect() -> CGRect {
        let baseRect = MouseCoordinateMapper.aspectFitRect(for: videoSize, in: bounds)
        guard let zoom else { return baseRect }
        return zoom.effectiveVideoRect(in: bounds, baseRect: baseRect)
    }
}
