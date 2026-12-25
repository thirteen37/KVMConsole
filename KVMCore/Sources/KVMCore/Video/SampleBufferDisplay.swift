@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Foundation
import QuartzCore

/// The render sink the coordinator fans frames out to. A protocol so tests can
/// substitute an inspectable fake for the real `AVSampleBufferDisplayLayer`-backed
/// `SampleBufferDisplay`.
public protocol SampleBufferDisplaying: AnyObject {
    func enqueue(_ sampleBuffer: CMSampleBuffer, renderMode: SampleBufferRenderMode)
    func flush()
    /// Drops queued frames but keeps the displayed image, ready for a new stream timeline.
    func discardQueuedFrames()
}

extension SampleBufferDisplaying {
    public func discardQueuedFrames() {}
}

public final class SampleBufferDisplay: SampleBufferDisplaying {
    public let layer: CALayer
    private let sampleLayer: AVSampleBufferDisplayLayer
    private var enqueuedCount = 0

    public init() {
        layer = CALayer()
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.masksToBounds = true
        layer.contentsGravity = .resizeAspect

        sampleLayer = AVSampleBufferDisplayLayer()
        sampleLayer.videoGravity = .resizeAspect
        sampleLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        sampleLayer.masksToBounds = true
        layer.addSublayer(sampleLayer)
    }

    public func setVideoTransform(_ transform: CGAffineTransform) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setAffineTransform(transform)
        CATransaction.commit()
    }

    public func enqueue(_ sampleBuffer: CMSampleBuffer, renderMode: SampleBufferRenderMode = .sampleBuffer) {
        switch renderMode {
        case .sampleBuffer:
            enqueueSampleBuffer(sampleBuffer, flushQueuedFrames: false)
        case .sampleBufferFlushingQueuedFrames:
            enqueueSampleBuffer(sampleBuffer, flushQueuedFrames: true)
        }
    }

    private func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer, flushQueuedFrames: Bool) {
        let renderer = sampleLayer.sampleBufferRenderer
        if renderer.status == .failed {
            KVMLog.video.error("Sample buffer display layer failed: \(String(describing: renderer.error), privacy: .public)")
            renderer.flush()
        }
        if flushQueuedFrames {
            renderer.flush()
        }
        enqueuedCount += 1
        if enqueuedCount == 1 || enqueuedCount % 120 == 0 {
            KVMLog.video.info("Sample buffer display layer enqueue count: \(self.enqueuedCount, privacy: .public)")
        }
        let enqueue = { [sampleLayer, layer] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sampleLayer.isHidden = false
            sampleLayer.frame = layer.bounds
            layer.contents = nil
            CATransaction.commit()
            sampleLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        }
        if Thread.isMainThread {
            enqueue()
        } else {
            DispatchQueue.main.async(execute: enqueue)
        }
    }

    public func discardQueuedFrames() {
        let discard = { [sampleLayer] in sampleLayer.sampleBufferRenderer.flush() }
        if Thread.isMainThread {
            discard()
        } else {
            DispatchQueue.main.async(execute: discard)
        }
    }

    public func flush() {
        enqueuedCount = 0
        KVMLog.video.info("Sample buffer display layer flush")
        let flush = { [layer, sampleLayer] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sampleLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            layer.contents = nil
            CATransaction.commit()
        }
        if Thread.isMainThread {
            flush()
        } else {
            DispatchQueue.main.async(execute: flush)
        }
    }
}

public enum SampleBufferRenderMode: Sendable {
    case sampleBuffer
    case sampleBufferFlushingQueuedFrames
}

public final class SampleBufferRenderCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let renderMode: SampleBufferRenderMode
    private weak var display: (any SampleBufferDisplaying)?
    private weak var minimapDisplay: (any SampleBufferDisplaying)?
    /// The most recent *accepted* frame, retained so a minimap attaching mid-stream
    /// (or while the host screen is static) can be seeded immediately instead of
    /// staying black until the next frame arrives.
    private var lastSampleBuffer: CMSampleBuffer?
    private var lastPresentationTime: CMTime?
    private var sampleObserver: (@Sendable (CMSampleBuffer) -> Void)?
    /// Frame rate is counted here, where every session's frames pass; sessions add bytes and
    /// round trips where they know them.
    public let stats = StreamStatsMeter()

    public init(flushQueuedFrames: Bool = false) {
        self.renderMode = flushQueuedFrames ? .sampleBufferFlushingQueuedFrames : .sampleBuffer
    }

    public init(renderMode: SampleBufferRenderMode) {
        self.renderMode = renderMode
    }

    public func attach(display: any SampleBufferDisplaying) {
        lock.lock()
        let displayChanged = self.display !== display
        if displayChanged {
            self.display = display
            lastPresentationTime = nil
        }
        lock.unlock()

        if displayChanged {
            display.flush()
        }
    }

    public func detach(display: any SampleBufferDisplaying) {
        lock.lock()
        if self.display === display {
            self.display = nil
            lastPresentationTime = nil
        }
        lock.unlock()
    }

    /// Attaches a secondary "minimap" display fed the same frames as the main
    /// `display`. This is a separate channel: attaching it must NOT evict the
    /// main display. On a fresh attach the minimap is seeded with the last
    /// accepted frame so it shows content immediately on a static host screen.
    public func attachMinimap(display: any SampleBufferDisplaying) {
        lock.lock()
        let changed = self.minimapDisplay !== display
        if changed {
            self.minimapDisplay = display
        }
        let seed = lastSampleBuffer
        lock.unlock()

        guard changed else { return }
        display.flush()
        if let seed {
            display.enqueue(seed, renderMode: renderMode)
        }
    }

    public func detachMinimap(display: any SampleBufferDisplaying) {
        lock.lock()
        if self.minimapDisplay === display {
            self.minimapDisplay = nil
        }
        lock.unlock()
    }

    public func enqueue(_ sampleBuffer: CMSampleBuffer) {
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        lock.lock()
        let observer = sampleObserver
        guard shouldAccept(presentationTime: presentationTime) else {
            lock.unlock()
            observer?(sampleBuffer)
            return
        }
        lastPresentationTime = presentationTime
        lastSampleBuffer = sampleBuffer
        let display = display
        let minimapDisplay = minimapDisplay
        lock.unlock()

        stats.recordFrame()

        observer?(sampleBuffer)
        display?.enqueue(sampleBuffer, renderMode: renderMode)
        minimapDisplay?.enqueue(sampleBuffer, renderMode: renderMode)
    }

    /// Installs an observer that fires for every sample buffer the coordinator
    /// receives (including ones that would be filtered out as non-monotonic).
    /// `LatencyBench` uses this to tap decoded frames without disturbing the
    /// production render pipeline.
    public func setSampleObserver(_ observer: (@Sendable (CMSampleBuffer) -> Void)?) {
        lock.lock()
        sampleObserver = observer
        lock.unlock()
    }

    public func flush() {
        lock.lock()
        lastPresentationTime = nil
        lastSampleBuffer = nil
        let display = display
        let minimapDisplay = minimapDisplay
        lock.unlock()

        display?.flush()
        minimapDisplay?.flush()
    }

    /// Starts a new stream timeline while keeping the current picture on screen, so a reconnect
    /// shows the last frame until the new stream's first frame replaces it. The new stream's
    /// timestamps may restart from zero, which `shouldAccept` would otherwise reject.
    public func restartTimeline() {
        lock.lock()
        lastPresentationTime = nil
        let display = display
        let minimapDisplay = minimapDisplay
        lock.unlock()

        display?.discardQueuedFrames()
        minimapDisplay?.discardQueuedFrames()
    }

    private func shouldAccept(presentationTime: CMTime) -> Bool {
        guard let lastPresentationTime else { return true }
        return CMTimeCompare(presentationTime, lastPresentationTime) > 0
    }
}
