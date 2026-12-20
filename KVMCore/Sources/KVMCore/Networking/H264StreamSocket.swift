@preconcurrency import CoreMedia
import Foundation
import os

public enum H264StreamError: Error, LocalizedError, Equatable {
    case invalidURL
    case frameTooShort
    case emptyPayload
    case unsupportedMessage
    case streamEndedBeforeFirstFrame
    case firstFrameTimedOut
    case streamStalled

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid H.264 stream URL."
        case .frameTooShort: return "H.264 stream frame is shorter than the 9-byte header."
        case .emptyPayload: return "H.264 stream frame has no video payload."
        case .unsupportedMessage: return "H.264 stream returned a non-binary message."
        case .streamEndedBeforeFirstFrame: return "H.264 stream closed before delivering a frame."
        case .firstFrameTimedOut: return "H.264 stream did not deliver a frame in time."
        case .streamStalled: return "H.264 stream stopped delivering frames."
        }
    }
}

public struct H264StreamFrame: Equatable, Sendable {
    public let isKeyFrame: Bool
    public let timestampMicros: UInt64
    public let payload: Data
    /// Host-clock time at which this frame's wire bytes were received.
    /// Always populated by the production WebSocket readers; consumed only by
    /// `LatencyBench`. Production rendering ignores it.
    public let wireArrivalHostTime: CMTime?

    public init(
        isKeyFrame: Bool,
        timestampMicros: UInt64,
        payload: Data,
        wireArrivalHostTime: CMTime? = nil
    ) {
        self.isKeyFrame = isKeyFrame
        self.timestampMicros = timestampMicros
        self.payload = payload
        self.wireArrivalHostTime = wireArrivalHostTime
    }
}

enum H264StreamBuffering {
    /// Unbounded on purpose: every P-frame references the one before it, so dropping any frame
    /// (say, during a burst after a Wi-Fi stall, or while the main thread is busy) corrupts the
    /// picture until the next keyframe, which NanoKVM may not send for a long time. A backlog
    /// drains in milliseconds because decoding is far faster than the frame rate.
    static func makeStream<Element>(
        _ build: (AsyncThrowingStream<Element, Error>.Continuation) -> Void
    ) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream(bufferingPolicy: .unbounded, build)
    }
}

/// Detects a stream that has gone silent. The NanoKVM sends frames continuously even for a
/// static screen, yet it can drop the video connection mid-stream in a way URLSession never
/// reports (the socket sits in CLOSE_WAIT and `receive()` waits forever), freezing the picture.
struct H264StreamWatchdog: Sendable {
    let timeout: Duration
    private let start = ContinuousClock.now
    private let lastFrame = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    init(timeout: Duration) {
        self.timeout = timeout
    }

    func frameArrived() {
        lastFrame.withLock { $0 = .now }
    }

    /// Returns once `timeout` passes without a frame: `.firstFrameTimedOut` if none ever
    /// arrived, else `.streamStalled`. Returns `nil` if cancelled first.
    func waitForStall() async -> H264StreamError? {
        while true {
            let last = lastFrame.withLock { $0 }
            let deadline = (last ?? start) + timeout
            if ContinuousClock.now >= deadline {
                return last == nil ? .firstFrameTimedOut : .streamStalled
            }
            do {
                try await Task.sleep(until: deadline)
            } catch {
                return nil
            }
        }
    }
}

public enum H264StreamFrameParser {
    public static func parse(_ data: Data) throws -> H264StreamFrame {
        guard data.count >= 9 else { throw H264StreamError.frameTooShort }

        let bytes = [UInt8](data.prefix(9))
        let timestamp = bytes[1..<9].enumerated().reduce(UInt64(0)) { partial, item in
            partial | (UInt64(item.element) << UInt64(item.offset * 8))
        }
        let payload = data.dropFirst(9)
        guard !payload.isEmpty else { throw H264StreamError.emptyPayload }

        return H264StreamFrame(
            isKeyFrame: bytes[0] == 1,
            timestampMicros: timestamp,
            payload: Data(payload)
        )
    }
}

public final class H264StreamSocket: @unchecked Sendable {
    private let device: Device
    private let token: String
    private let session: URLSession
    private var task: URLSessionWebSocketTask?

    public init(device: Device, token: String, session: URLSession = .shared) {
        self.device = device
        self.token = token
        self.session = session
    }

    /// - Parameter frameTimeout: when non-nil, the stream fails if no decodable frame arrives
    ///   within this interval: `.firstFrameTimedOut` before the first frame (e.g. while the
    ///   device's streamer restarts), `.streamStalled` after it (the device silently dropped us).
    public func frames(frameTimeout: Duration? = nil) throws -> AsyncThrowingStream<H264StreamFrame, Error> {
        guard let url = streamURL else { throw H264StreamError.invalidURL }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("nano-kvm-token=\(token)", forHTTPHeaderField: "Cookie")

        let webSocketTask = session.webSocketTask(with: request)
        task = webSocketTask

        return H264StreamBuffering.makeStream { continuation in
            webSocketTask.resume()

            let watchdog = frameTimeout.map(H264StreamWatchdog.init(timeout:))
            let timeoutTask: Task<Void, Never>? = watchdog.map { watchdog in
                Task {
                    guard let error = await watchdog.waitForStall() else { return }
                    continuation.finish(throwing: error)
                    webSocketTask.cancel(with: .goingAway, reason: nil)
                }
            }

            let receiveTask = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await webSocketTask.receive()
                        switch message {
                        case .data(let data):
                            let wireArrival = CMClockGetTime(CMClockGetHostTimeClock())
                            do {
                                let parsed = try H264StreamFrameParser.parse(data)
                                let stamped = H264StreamFrame(
                                    isKeyFrame: parsed.isKeyFrame,
                                    timestampMicros: parsed.timestampMicros,
                                    payload: parsed.payload,
                                    wireArrivalHostTime: wireArrival
                                )
                                watchdog?.frameArrived()
                                continuation.yield(stamped)
                                webSocketTask.send(.data(Self.ackMessage(for: parsed.timestampMicros))) { _ in }
                            } catch H264StreamError.frameTooShort, H264StreamError.emptyPayload {
                                continue
                            }
                        case .string:
                            throw H264StreamError.unsupportedMessage
                        @unknown default:
                            throw H264StreamError.unsupportedMessage
                        }
                    }
                    continuation.finish()
                } catch {
                    timeoutTask?.cancel()
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }

            continuation.onTermination = { @Sendable _ in
                timeoutTask?.cancel()
                receiveTask.cancel()
                webSocketTask.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    public func cancel() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    /// Frames the device may send ahead of our acks (firmware 2.5.0+; older firmware ignores
    /// the `flow` query and discards our acks). Without it the device queues frames on a slow
    /// link until latency balloons or a 2 s write timeout drops the socket. When the window is
    /// full it skips to the next keyframe, so what arrives always decodes. 8 matches the web UI.
    static let flowWindow = 8

    /// Ack for a received frame: message type 2, then its timestamp as little-endian UInt64.
    static func ackMessage(for timestampMicros: UInt64) -> Data {
        withUnsafeBytes(of: timestampMicros.littleEndian) { Data([2]) + $0 }
    }

    var streamURL: URL? {
        var components = URLComponents()
        components.scheme = device.webSocketScheme
        components.host = device.host
        let isDefaultPort = (device.scheme == .http && device.port == 80) || (device.scheme == .https && device.port == 443)
        if !isDefaultPort {
            components.port = device.port
        }
        components.path = "/api/stream/h264/direct"
        components.queryItems = [URLQueryItem(name: "flow", value: String(Self.flowWindow))]
        return components.url
    }
}
