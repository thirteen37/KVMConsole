import Foundation

/// Collects frame, byte and round-trip samples from the stream so the viewer toolbar can
/// show frame rate, bitrate and latency. Fed from the decode loop and control socket threads;
/// sampled from the main actor.
public final class StreamStatsMeter: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        public var framesPerSecond: Double
        /// `nil` for sources that don't report encoded bytes (e.g. RFB).
        public var bitsPerSecond: Double?
        /// Latest control-socket ping, `nil` until one has completed.
        public var roundTrip: Duration?

        public var summary: String {
            var parts = ["\(Int(framesPerSecond.rounded())) fps"]
            if let bitsPerSecond {
                parts.append(bitsPerSecond >= 1_000_000
                    ? String(format: "%.1f Mb/s", bitsPerSecond / 1_000_000)
                    : "\(Int((bitsPerSecond / 1_000).rounded())) kb/s")
            }
            if let roundTrip {
                let milliseconds = Double(roundTrip.components.seconds) * 1_000
                    + Double(roundTrip.components.attoseconds) / 1e15
                parts.append("\(Int(milliseconds.rounded())) ms")
            }
            return parts.joined(separator: " · ")
        }
    }

    private let lock = NSLock()
    private var windowStart: ContinuousClock.Instant
    private var frames = 0
    private var bytes = 0
    private var reportsBytes = false
    private var roundTrip: Duration?

    public init(now: ContinuousClock.Instant = .now) {
        windowStart = now
    }

    public func recordFrame() {
        lock.withLock { frames += 1 }
    }

    public func recordBytes(_ count: Int) {
        lock.withLock {
            bytes += count
            reportsBytes = true
        }
    }

    public func recordRoundTrip(_ duration: Duration) {
        lock.withLock { roundTrip = duration }
    }

    /// Rates since the previous snapshot; starts a new window.
    public func takeSnapshot(now: ContinuousClock.Instant = .now) -> Snapshot {
        lock.withLock {
            let elapsed = windowStart.duration(to: now)
            let seconds = max(
                Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                .ulpOfOne
            )
            let snapshot = Snapshot(
                framesPerSecond: Double(frames) / seconds,
                bitsPerSecond: reportsBytes ? Double(bytes * 8) / seconds : nil,
                roundTrip: roundTrip
            )
            windowStart = now
            frames = 0
            bytes = 0
            return snapshot
        }
    }

    /// Forgets everything, e.g. when the viewer connects to a fresh session.
    public func reset(now: ContinuousClock.Instant = .now) {
        lock.withLock {
            windowStart = now
            frames = 0
            bytes = 0
            reportsBytes = false
            roundTrip = nil
        }
    }
}
