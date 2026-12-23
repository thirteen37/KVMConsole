import Foundation

/// Picks the NanoKVM's H.264 bitrate from how long frames queue on the way. Each frame's
/// arrival time minus its device capture time, above the lowest seen in the last 30 s, is
/// the delay the link adds. Past 1 s it steps down a level; after a clean stretch it tries
/// a level up, and waits twice as long after a try that brought the queue straight back.
/// Kept by the session across reconnects, so a stalled stream doesn't restart at the top.
final class NanoKVMBitrateController: @unchecked Sendable {
    /// The device clamps to 500...10000 kbps; 3000 is its default and the web UI's.
    static let levels = [3000, 2000, 1000, 500]

    private static let congested = 1.0
    private static let clear = 0.3
    private static let baselineWindow = 30.0
    private static let minimumChangeGap = 5.0
    private static let initialHoldoff = 30.0
    private static let maximumHoldoff = 240.0
    private static let probeGrace = 15.0

    private let lock = NSLock()
    private var level = 0
    private var samples: [(arrival: Double, delay: Double)] = []
    private var lastChange: Double?
    private var lastStepUp: Double?
    private var clearSince: Double?
    private var holdoff = initialHoldoff

    var kbps: Int { lock.withLock { Self.levels[level] } }

    /// Forget the old stream's timing; the level stays.
    func streamStarted() {
        lock.withLock {
            samples.removeAll()
            lastChange = nil
            clearSince = nil
        }
    }

    /// The stream stalled or dropped: the strongest sign the bitrate is too high.
    func streamLost() {
        lock.withLock { level = min(level + 1, Self.levels.count - 1) }
    }

    /// Returns a bitrate to apply when this frame calls for a change.
    /// - Parameters:
    ///   - deviceMicros: the frame's capture time on the device.
    ///   - arrival: when it came off the socket, in seconds on any steady local clock.
    func frame(deviceMicros: UInt64, arrival: Double) -> Int? {
        lock.withLock {
            let delay = arrival - Double(deviceMicros) / 1_000_000
            samples.append((arrival, delay))
            samples.removeFirst(samples.prefix { arrival - $0.arrival > Self.baselineWindow }.count)
            let queue = delay - samples.map(\.delay).min()!
            if queue >= Self.clear || clearSince == nil { clearSince = arrival }

            let settled = lastChange.map { arrival - $0 >= Self.minimumChangeGap } ?? true
            if queue > Self.congested, settled, level < Self.levels.count - 1 {
                if let lastStepUp, arrival - lastStepUp < Self.probeGrace {
                    holdoff = min(holdoff * 2, Self.maximumHoldoff)
                }
                return change(to: level + 1, at: arrival)
            }
            if level > 0, let clearSince, arrival - clearSince >= holdoff {
                if let lastStepUp, arrival - lastStepUp >= Self.probeGrace { holdoff = Self.initialHoldoff }
                lastStepUp = arrival
                return change(to: level - 1, at: arrival)
            }
            return nil
        }
    }

    private func change(to newLevel: Int, at arrival: Double) -> Int {
        level = newLevel
        // The encoder restarts, which can shift its clock: start the baseline over.
        samples.removeAll()
        lastChange = arrival
        clearSince = arrival
        return Self.levels[level]
    }
}
