@preconcurrency import CoreMedia
import CoreGraphics
import Foundation
import Network

public actor RFBClient {
    public typealias SampleBufferHandler = @Sendable (CMSampleBuffer) -> Void
    public typealias VideoSizeHandler = @Sendable (CGSize) -> Void
    public typealias AuthenticatedHandler = @Sendable () -> Void
    public typealias RoundTripHandler = @Sendable (Duration) -> Void
    public typealias CursorHandler = @Sendable (RemoteCursor) -> Void

    /// A quiet screen sends nothing, so liveness needs a probe the server must answer: a
    /// non-incremental request for one pixel. Core RFB, unlike Fence, which Apple's server
    /// may not speak (and it has dropped updates over a message it disliked before).
    static let probeInterval: Duration = .seconds(2)
    /// Apple has taken over 4 s to answer a probe on a ~400 kb/s link.
    static let stallTimeout: Duration = .seconds(10)

    private let device: Device
    private let profile: RFBSessionProfile
    private let onSampleBuffer: SampleBufferHandler
    /// High Performance's decoded frames: each a buffer of its own, unlike the framebuffer.
    private let onMediaSampleBuffer: SampleBufferHandler
    private let onVideoSize: VideoSizeHandler
    private let onAuthenticated: AuthenticatedHandler
    private let onRoundTrip: RoundTripHandler
    private let onCursor: CursorHandler
    private var cursorCache = RFBAppleCursorCache()
    private let queue = DispatchQueue(label: "com.kvmconsole.rfb.connection")
    private let framebuffer = RFBFramebuffer()
    private let writer = RFBConnectionWriter()
    private let inputSender: RFBInputSender

    private var connection: NWConnection?
    private var zrleDecoder: RFBZRLEDecoder?
    /// Apple's Adaptive tiles. It keeps its own framebuffer, which its tiles copy from.
    private var adaptiveDecoder: RFBAppleAdaptiveDecoder?

    /// Adaptive's bytes don't depend on the pixel format, so ask for the 32 bits Apple's
    /// viewer asks for (16 saved bandwidth only for ZRLE).
    private var pixelFormat: RFBPixelFormat {
        adaptiveDecoder != nil ? .bgra : profile.pixelFormat
    }
    private var receiveTimeoutSeconds: TimeInterval?
    private var continuousUpdatesActive = false
    private var framebufferPollTask: Task<Void, Never>?
    private var livenessTasks: [Task<Void, Never>] = []
    private var watchdog: StreamWatchdog?
    private var probeSentAt: ContinuousClock.Instant?
    private var stalled = false
    /// The Mac pushes updates on its own, so asking after each one only adds requests.
    private var pushArmed = false
    private var appleDialectNegotiated = false
    /// MD5 of the Apple DH shared secret, which the record layer's rekey is wrapped under.
    private var appleWrapKey: Data?
    /// Set once the Mac's rekey arrives: from then on every byte read is inside records.
    private var recordOpener: RFBAppleRecordOpener?
    /// Opened record bodies not read yet: a message can span records, or share one.
    private var openedBytes = Data()
    /// Set in High Performance mode: the session's media-stream keys, which also mark the
    /// mode as running (it needs the record layer, or the keys would cross in the clear).
    private var mediaOffers: RFBAppleMediaOffers?
    /// The Mac named its ports (message 1), which allows one offer.
    private var mediaOfferDue = false
    /// Overlapping offers crashed WindowServer on the Mac, so only one goes out at a time.
    private var mediaOfferOutstanding = false
    /// The Mac has laid out the virtual display, so an offer can name its size.
    private var virtualDisplayShowing = false
    /// The stream's UDP legs, open from the Mac's naming its ports until the session ends.
    private var mediaReceiver: RFBAppleMediaReceiver?
    /// The size the window wants the virtual display at, kept until it can go out.
    private var wantedDisplay: (pixels: (width: Int, height: Int), points: (width: Int, height: Int))?
    /// The size last sent, which the Mac lays out and then names its ports for again.
    private var sentDisplay: (width: Int, height: Int)?
    private var displayChangeOutstanding = false
    /// The stream has been answered once: the window's size waits for that, as Apple's
    /// viewer's does, so the displays the Mac restores come up first.
    private var mediaAnswered = false
    /// The viewer's mute, kept for each new set of legs.
    private var soundMuted = false
    /// Why the session ended, when the media stream ended it rather than the connection.
    private var mediaFailure: RFBError?

    public init(
        device: Device,
        profile: RFBSessionProfile,
        onSampleBuffer: @escaping SampleBufferHandler,
        onMediaSampleBuffer: SampleBufferHandler? = nil,
        onVideoSize: @escaping VideoSizeHandler,
        onAuthenticated: @escaping AuthenticatedHandler = {},
        onRoundTrip: @escaping RoundTripHandler = { _ in },
        onCursor: @escaping CursorHandler = { _ in }
    ) {
        self.device = device
        self.profile = profile
        self.onSampleBuffer = onSampleBuffer
        self.onMediaSampleBuffer = onMediaSampleBuffer ?? onSampleBuffer
        self.onVideoSize = onVideoSize
        self.onAuthenticated = onAuthenticated
        self.onRoundTrip = onRoundTrip
        self.onCursor = onCursor
        self.inputSender = RFBInputSender(inputEchoUpdatePolicy: profile.inputEchoUpdatePolicy)
    }

    public func connectAndRun(password: String) async throws {
        KVMLog.rfb.info("Connecting RFB to \(self.device.host, privacy: .public):\(self.device.port, privacy: .public)")
        let connection = makeConnection()
        self.connection = connection
        writer.setConnection(connection)
        try await start(connection)
        KVMLog.rfb.info("RFB TCP connection ready")

        do {
            receiveTimeoutSeconds = 15
            try await handshake(password: password)
            receiveTimeoutSeconds = nil
            startLivenessProbe()
            try await updateLoop()
        } catch {
            receiveTimeoutSeconds = nil
            close()
            let failure = mediaFailure ?? (stalled ? RFBError.stalled : error)
            if profile.fallsBackToStandard, let reason = (failure as? RFBError)?.mediaStreamReason {
                throw RFBError.highPerformanceFallback(reason)
            }
            throw failure
        }
    }

    public func close() {
        inputSender.cancel()
        framebufferPollTask?.cancel()
        framebufferPollTask = nil
        livenessTasks.forEach { $0.cancel() }
        livenessTasks = []
        mediaReceiver?.close()
        mediaReceiver = nil
        writer.close()
        connection = nil
    }

    public nonisolated func sendKeyboardReport(
        _ report: HIDKeyboardReport,
        onDrained: (@Sendable () -> Void)? = nil
    ) {
        inputSender.sendKeyboardReport(report, writer: writer, onDrained: onDrained)
    }

    public nonisolated func sendMouseReport(_ report: HIDMouseAbsoluteReport) async {
        inputSender.sendMouseReport(report, writer: writer)
    }

    public nonisolated static func rfbCoordinate(from absoluteValue: UInt16, upperBound: Int) -> UInt16 {
        guard upperBound > 1 else { return 0 }
        let clamped = max(1, min(32_768, Int(absoluteValue)))
        let normalized = Double(clamped - 1) / 32_767.0
        return UInt16((normalized * Double(upperBound - 1)).rounded())
    }

    /// `cgButtonOrder`: a Mac on 3.889 reads the mask as macOS button numbers (left,
    /// right, centre), which is HID's order, not RFB's (left, middle, right).
    public nonisolated static func rfbButtonMask(from hidButtons: UInt8, cgButtonOrder: Bool = false) -> UInt8 {
        if cgButtonOrder { return hidButtons & 0x07 }
        var mask: UInt8 = 0
        if hidButtons & 0x01 != 0 { mask |= 0x01 }
        if hidButtons & 0x04 != 0 { mask |= 0x02 }
        if hidButtons & 0x02 != 0 { mask |= 0x04 }
        return mask
    }

    /// The framebuffer's pixel size from an `AppleDisplayLayout` payload (after its u16 length).
    nonisolated static func appleLayoutFramebufferSize(_ payload: Data) -> (width: Int, height: Int)? {
        var reader = RFBByteReader(payload)
        guard (try? reader.skip(6)) != nil,
              let width = try? reader.readUInt16(),
              let height = try? reader.readUInt16(),
              width > 0, height > 0 else { return nil }
        return (Int(width), Int(height))
    }

    /// Whether an `AppleDisplayLayout` payload's flags (bit 0) say the session is on a
    /// virtual display.
    nonisolated static func appleLayoutIsVirtualDisplay(_ payload: Data) -> Bool {
        var reader = RFBByteReader(payload)
        guard (try? reader.skip(0x0e)) != nil, let flags = try? reader.readUInt32() else { return false }
        return flags & 1 != 0
    }

    static func endpointPort(from devicePort: Int) -> NWEndpoint.Port {
        UInt16(exactly: devicePort).flatMap(NWEndpoint.Port.init(rawValue:)) ?? .rfb
    }

    private func makeConnection() -> NWConnection {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        return NWConnection(
            host: NWEndpoint.Host(device.host),
            port: Self.endpointPort(from: device.port),
            using: parameters
        )
    }

    private func start(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumeBox = RFBReadyContinuationBox(continuation: continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumeBox.resume(.success(()))
                case .failed(let error):
                    resumeBox.resume(.failure(error))
                case .cancelled:
                    resumeBox.resume(.failure(RFBError.connectionClosed))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 15) {
                resumeBox.resume(.failure(RFBError.timeout("opening TCP connection")))
            }
        }
    }

    private func handshake(password: String) async throws {
        let serverGreeting = try await readExact(byteCount: 12)
        let serverVersion = try RFBProtocolVersion(greeting: serverGreeting)
        KVMLog.rfb.info("RFB server version \(serverVersion.major, privacy: .public).\(serverVersion.minor, privacy: .public)")
        guard serverVersion.major == 3, serverVersion.minor >= 8 else {
            throw RFBError.unsupportedProtocolVersion("\(serverVersion.major).\(serverVersion.minor)")
        }
        // Apple's dialect only to a server that offers it (Apple's viewer sends 3.3 elsewhere).
        let appleDialect = profile.applePushIntervalMicros != nil && serverVersion == .v3_889
        let versionSentAt = ContinuousClock.now
        try await send((appleDialect ? RFBProtocolVersion.v3_889 : .v3_8).wireData)
        appleDialectNegotiated = appleDialect

        let securityTypeCount = Int(try await readExact(byteCount: 1)[0])
        // The version out and the security types back: one round trip. Logged, not acted on:
        // over Tailscale the first exchange often takes the relay before the direct path.
        let roundTrip = versionSentAt.duration(to: .now)
        KVMLog.rfb.info("RFB handshake round trip \(Int(roundTrip.seconds * 1000), privacy: .public) ms")
        if securityTypeCount == 0 {
            let reason = try await readReasonString()
            throw RFBError.authenticationFailed(reason)
        }
        let securityBytes = try await readExact(byteCount: securityTypeCount)
        let offered = securityBytes.compactMap(RFBSecurityType.init(rawValue:))
        KVMLog.rfb.info("RFB offered security types: \(securityBytes.map(String.init).joined(separator: ","), privacy: .public)")
        let selected = try RFBAuthentication.selectSecurityType(offered: offered, profile: profile)
        KVMLog.rfb.info("RFB selected security type \(selected.rawValue, privacy: .public)")
        try await send(Data([selected.rawValue]))

        switch selected {
        case .none:
            break
        case .vncAuthentication:
            let challenge = try await readExact(byteCount: 16)
            let response = try RFBAuthentication.vncChallengeResponse(password: password, challenge: challenge)
            try await send(response)
        case .appleDiffieHellman30:
            let keyHeader = try await readExact(byteCount: 4)
            var keyHeaderReader = RFBByteReader(keyHeader)
            let generator = try keyHeaderReader.readUInt16()
            let keySize = Int(try keyHeaderReader.readUInt16())
            KVMLog.rfb.info("RFB Apple DH material received: generator \(generator, privacy: .public), key size \(keySize, privacy: .public)")
            let modulus = try await readExact(byteCount: keySize)
            let serverPublicKey = try await readExact(byteCount: keySize)
            let (response, wrapKey) = try RFBAuthentication.appleDiffieHellmanExchange(
                username: device.username,
                password: password,
                generator: generator,
                modulus: modulus,
                serverPublicKey: serverPublicKey
            )
            appleWrapKey = wrapKey
            try await send(response)
            KVMLog.rfb.info("RFB Apple DH response sent")
        case .appleSecurity33, .appleSecurity35, .appleSecurity36:
            throw RFBError.authenticationFailed("Apple Screen Sharing security type \(selected.rawValue) is not implemented.")
        case .invalid:
            throw RFBError.authenticationFailed("The server selected an invalid security type.")
        }

        let resultData = try await readExact(byteCount: 4)
        var resultReader = RFBByteReader(resultData)
        let result = try resultReader.readUInt32()
        guard result == 0 else {
            // A Mac sends the reason string only to an RFB 3.8 viewer.
            let reason = appleDialect ? nil : try? await readReasonString()
            throw RFBError.authenticationFailed(reason ?? "security result \(result)")
        }
        onAuthenticated()

        // 0x80 asks a Mac for its extended ServerInit; 0x01 shares the session.
        try await send(Data([appleDialect ? 0x81 : 1]))
        let serverInit = try await readExact(byteCount: 24)
        var reader = RFBByteReader(serverInit)
        let width = Int(try reader.readUInt16())
        let height = Int(try reader.readUInt16())
        KVMLog.rfb.info("RFB server init framebuffer \(width, privacy: .public)x\(height, privacy: .public)")
        _ = try RFBPixelFormat(reader: &reader)
        let nameLength = Int(try reader.readUInt32())
        if nameLength > 0 {
            _ = try await readExact(byteCount: nameLength)
        }
        if appleDialect && profile.usesAppleAdaptive {
            adaptiveDecoder = RFBAppleAdaptiveDecoder()
        }
        try resizeFramebuffer(width: width, height: height)

        if appleDialect {
            // Cleartext prelude, as Apple's viewer sends at its default encryption level.
            try await send(RFBClientMessage.appleViewerInfo)
            try await send(RFBClientMessage.appleSetModeControl)
            if let appleWrapKey {
                try await startRecordLayer(wrapKey: appleWrapKey)
            }
        }
        if profile.usesAppleHighPerformance, recordOpener != nil {
            mediaOffers = RFBAppleMediaOffers()
            // Apple's viewer's opening display: 1920×1080 points at 2x, not yet dynamic.
            // Its pixel format waits for the display's layout.
            try await send(RFBClientMessage.appleSetDisplayConfiguration(
                pixels: (3840, 2160), points: (1920, 1080), dynamic: false
            ))
            KVMLog.rfb.info("RFB High Performance: virtual display requested")
        } else {
            if profile.fallsBackToStandard {
                // Standard's own profile draws Adaptive tiles, which this one doesn't ask for.
                throw RFBError.highPerformanceFallback("the session isn't encrypted, and the stream's keys would cross in the clear")
            }
            if profile.usesAppleHighPerformance {
                KVMLog.rfb.info("RFB High Performance needs an encrypted session; using Standard")
            }
            try await send(RFBClientMessage.setPixelFormat(pixelFormat))
        }
        try await send(RFBClientMessage.setEncodings(preferredEncodings()))
        // On 3.889 the Mac opens with a display layout, and the full-screen request
        // follows that (see `appleDisplayLayout`); asking now would fetch the screen twice.
        if !appleDialect {
            try await sendFullUpdateRequest(incremental: false)
        }
        if appleDialect {
            inputSender.useCGButtonOrder()
            try await armApplePush(width: width, height: height)
        }

        if profile.usesContinuousUpdates {
            try await send(RFBClientMessage.enableContinuousUpdates(
                enable: true,
                x: 0,
                y: 0,
                width: UInt16(max(0, min(Int(UInt16.max), width))),
                height: UInt16(max(0, min(Int(UInt16.max), height)))
            ))
            continuousUpdatesActive = true
            KVMLog.rfb.info("RFB ContinuousUpdates requested for full framebuffer")
        }

        if let pollInterval = profile.framebufferPollInterval, pollInterval > 0 {
            startFramebufferPollLoop(interval: pollInterval)
        }
    }

    /// Apple's viewer encrypts every session: without it keystrokes, and later the media
    /// stream's SRTP keys, cross the network in the clear. Both commands go out back to back,
    /// as the Mac switches its own cipher the moment it sends the rekey.
    private func startRecordLayer(wrapKey: Data) async throws {
        try await send(RFBClientMessage.appleSetEncryptionStart)
        try await send(RFBClientMessage.appleDecryptInbound)
        let keys = try await awaitRekey(wrapKey: wrapKey)
        try writer.startSealing(keys: keys)
        recordOpener = try RFBAppleRecordOpener(keys: keys)
        KVMLog.rfb.info("RFB Apple record layer active")
    }

    /// Nothing asked for can come before the rekey; the Mac may send a Bell or a MiscStatus.
    private func awaitRekey(wrapKey: Data) async throws -> RFBAppleRecordKeys {
        while true {
            switch try await readExact(byteCount: 1)[0] {
            case 0:
                var header = RFBByteReader(try await readExact(byteCount: 3))
                try header.skip(1)
                let rectangles = try header.readUInt16()
                guard rectangles > 0 else { continue }
                var rectangle = RFBByteReader(try await readExact(byteCount: 12))
                try rectangle.skip(8)
                let encoding = try rectangle.readInt32()
                guard encoding == RFBAppleRecordLayer.rekeyEncoding, rectangles == 1 else {
                    throw RFBError.malformedMessage("encoding \(encoding) in \(rectangles) rectangle(s) before the rekey")
                }
                let body = try await readExact(byteCount: RFBAppleRecordLayer.rekeyLength)
                return try RFBAppleRecordLayer.unwrapRekey(body, wrapKey: wrapKey)
            case 2:
                continue
            case 0x14:
                var header = RFBByteReader(try await readExact(byteCount: 3))
                try header.skip(1)
                _ = try await readExact(byteCount: Int(try header.readUInt16()))
            case let other:
                throw RFBError.malformedMessage("server message type \(other) before the rekey")
            }
        }
    }

    private func resizeFramebuffer(width: Int, height: Int) throws {
        try framebuffer.resize(width: width, height: height)
        adaptiveDecoder?.resize(width: width, height: height)
        inputSender.updateFramebufferSize(width: width, height: height)
        onVideoSize(CGSize(width: width, height: height))
    }

    /// `AutoFrameBufferUpdate` over the whole screen. A display layout disarms it.
    /// High Performance arms one pixel: cursor shapes and layouts still come, and the Mac is
    /// never left holding a request for a display that may have shrunk.
    private func armApplePush(width: Int, height: Int) async throws {
        guard let interval = profile.applePushIntervalMicros else { return }
        let (width, height) = mediaOffers == nil ? (width, height) : (1, 1)
        try await send(RFBClientMessage.appleAutoFramebufferUpdate(
            intervalMicros: interval,
            width: UInt16(clamping: width),
            height: UInt16(clamping: height)
        ))
        pushArmed = true
        KVMLog.rfb.info("RFB Apple 3.889 push armed at \(interval, privacy: .public) µs over \(width, privacy: .public)x\(height, privacy: .public)")
    }

    private func startLivenessProbe() {
        let watchdog = StreamWatchdog(timeout: Self.stallTimeout)
        watchdog.frameArrived()
        self.watchdog = watchdog
        livenessTasks = [
            Task { [weak self] in
                while (try? await Task.sleep(for: Self.probeInterval)) != nil {
                    await self?.sendProbe()
                }
            },
            Task { [weak self] in
                guard await watchdog.waitForStall() != nil else { return }
                await self?.failStalled()
            },
        ]
    }

    private func sendProbe() {
        if probeSentAt == nil { probeSentAt = .now }
        writer.sendImmediately(RFBClientMessage.framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: 1, height: 1))
    }

    private func failStalled() {
        KVMLog.rfb.info("RFB server stopped answering probes; dropping the connection")
        stalled = true
        writer.close()
    }

    /// Periodically nudges the server with incremental FBURs so it always
    /// has a request to drain when the framebuffer changes. Apple Screen
    /// Sharing only emits an update when there is a pending FBUR; in
    /// steady-state we already keep one pending from `handleFramebufferUpdate`,
    /// but the inter-update gap stretches as the server's capture cycle
    /// slows down on a quiet screen. Pumping at 30 Hz keeps the cycle hot.
    private func startFramebufferPollLoop(interval: TimeInterval) {
        framebufferPollTask?.cancel()
        let nanos = UInt64(max(0.001, interval) * 1_000_000_000)
        framebufferPollTask = Task(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                guard let strongSelf = self else { return }
                await strongSelf.pollFramebufferTick()
            }
        }
        KVMLog.rfb.info("RFB framebuffer poll started at \(1.0 / interval, privacy: .public) Hz")
    }

    private func pollFramebufferTick() {
        sendFullUpdateRequestImmediate(incremental: true)
    }

    private func preferredEncodings() -> [RFBEncoding] {
        if mediaOffers != nil {
            // The media stream first, from the first list on: the Mac then sends no pixels,
            // which keeps its update thread from framing a record while it frames an answer.
            return [.appleMediaStream, .zrle, .raw, .lastRect, .appleDisplayLayout, .appleDisplayInfo, .appleCursor, .appleCursorPosition]
        }
        if adaptiveDecoder != nil {
            // The Mac codes every rectangle in the first codec listed, and its tiles copy
            // from the decoder's own framebuffer, so list nothing else that draws.
            // ponytail: a ZRLE (lossless) rect would not reach the decoder's copy source;
            // the Mac was not seen to send one with Adaptive listed first.
            return [.appleAdaptive, .zrle, .lastRect, .appleDisplayLayout, .appleDisplayInfo, .appleCursor, .appleCursorPosition]
        }
        var encodings: [RFBEncoding] = [.zrle, .copyRect, .raw, .desktopSize, .lastRect, .fence]
        if profile.usesContinuousUpdates {
            encodings.append(.continuousUpdates)
        }
        if appleDialectNegotiated {
            encodings += [.appleDisplayLayout, .appleDisplayInfo, .appleCursor, .appleCursorPosition]
        }
        return encodings
    }

    private func updateLoop() async throws {
        while !Task.isCancelled {
            let messageType = try await readExact(byteCount: 1)[0]
            switch messageType {
            case 0:
                try await handleFramebufferUpdate()
            case 1:
                try await skipSetColourMapEntries()
            case 2:
                break
            case 3:
                try await skipServerCutText()
            case 150:
                // EndOfContinuousUpdates — a single-byte marker the server
                // sends to acknowledge our `EnableContinuousUpdates(enable=0)`
                // (or, on some servers, the initial enable). Nothing else to
                // read; just clear the local flag so the receive loop falls
                // back to client-pulled updates from here on.
                continuousUpdatesActive = false
                KVMLog.rfb.info("RFB ContinuousUpdates ended by server")
            case 0x14:
                // Apple MiscStatus: `14 00 00 04 00 01` and a u16 command (heartbeat, etc.).
                _ = try await readExact(byteCount: 7)
            case 248:
                try await handleServerFence()
            default:
                throw RFBError.malformedMessage("unsupported server message type \(messageType)")
            }
        }
    }

    private func handleFramebufferUpdate() async throws {
        let wireArrivalHostTime = CMClockGetTime(CMClockGetHostTimeClock())
        // ponytail: any update counts as the probe's answer, so an unrelated update that
        // lands first reads short; good enough for a toolbar readout.
        if let probeSentAt {
            onRoundTrip(probeSentAt.duration(to: .now))
            self.probeSentAt = nil
        }
        let header = try await readExact(byteCount: 3)
        var headerReader = RFBByteReader(header)
        try headerReader.skip(1)
        let rectangleCount = Int(try headerReader.readUInt16())

        // Fire-and-forget the next incremental request so the receive loop
        // can immediately start reading rectangle data while the request
        // races toward the server, shaving one network-write round-trip
        // off every framebuffer update cycle. We keep doing this even
        // when `ContinuousUpdates` is in flight: a server that supports
        // CU treats incoming FBURs as harmless triggers, and a server
        // that silently ignored our `EnableContinuousUpdates` (rather
        // than acknowledging or refusing it) still needs FBURs to send
        // anything at all.
        if !pushArmed {
            sendFullUpdateRequestImmediate(incremental: true)
        }

        // Buffer every rectangle's metadata + payload first so the actual
        // pixel writes happen inside a single CVPixelBuffer lock below.
        // This also keeps the lock off the network read path.
        var rectangles: [PendingRectangle] = []
        rectangleLoop: for _ in 0..<rectangleCount {
            let rectangleHeader = try await readExact(byteCount: 12)
            var rectangleReader = RFBByteReader(rectangleHeader)
            let rectangle = try RFBRectangle(reader: &rectangleReader)
            switch rectangle.encoding {
            case RFBEncoding.raw.rawValue:
                let pixelCount = Int(rectangle.width) * Int(rectangle.height)
                if pixelFormat == .rgb565 {
                    let bytes = try await readExact(byteCount: pixelCount * 2)
                    rectangles.append(.raw(rectangle, RFBPixelFormat.bgraBytes(fromRGB565: bytes)))
                } else {
                    let bytes = try await readExact(byteCount: pixelCount * 4)
                    rectangles.append(.raw(rectangle, bytes))
                }
            case RFBEncoding.copyRect.rawValue:
                let payload = try await readExact(byteCount: 4)
                var copyReader = RFBByteReader(payload)
                let sourceX = try copyReader.readUInt16()
                let sourceY = try copyReader.readUInt16()
                rectangles.append(.copy(rectangle, sourceX, sourceY))
            case RFBEncoding.zrle.rawValue:
                let lengthData = try await readExact(byteCount: 4)
                var lengthReader = RFBByteReader(lengthData)
                let length = Int(try lengthReader.readUInt32())
                let compressedData = try await readExact(byteCount: length)
                if zrleDecoder == nil {
                    zrleDecoder = try RFBZRLEDecoder(pixelFormat: pixelFormat)
                }
                rectangles.append(.zrle(rectangle, compressedData))
            case RFBEncoding.desktopSize.rawValue:
                // Any pre-resize rectangles were sized for the old framebuffer
                // dimensions, so applying them to the freshly allocated post-
                // resize buffer would either trip the writer's bounds check or
                // land at wrong coordinates. Discard them — the pre-opt code
                // also lost their visual content here because the old buffer
                // was deallocated by resize().
                rectangles.removeAll(keepingCapacity: true)
                try resizeFramebuffer(width: Int(rectangle.width), height: Int(rectangle.height))
                try await sendFullUpdateRequest(incremental: false)
                if profile.usesContinuousUpdates {
                    // CU is bound to a rectangle; re-arm it over the new size so
                    // the server keeps pushing covering the whole framebuffer.
                    try await send(RFBClientMessage.enableContinuousUpdates(
                        enable: true,
                        x: 0,
                        y: 0,
                        width: rectangle.width,
                        height: rectangle.height
                    ))
                    continuousUpdatesActive = true
                }
            case RFBEncoding.lastRect.rawValue:
                break rectangleLoop
            case RFBEncoding.appleAdaptive.rawValue:
                var lengthReader = RFBByteReader(try await readExact(byteCount: 4))
                let length = Int(try lengthReader.readUInt32())
                guard length <= 100_000_000 else {
                    throw RFBError.malformedMessage("Adaptive rectangle of \(length) bytes")
                }
                rectangles.append(.adaptive(rectangle, [UInt8](try await readExact(byteCount: length))))
            case RFBEncoding.appleCursor.rawValue:
                var header = RFBByteReader(try await readExact(byteCount: 8))
                let id = try header.readUInt32()
                let length = Int(try header.readUInt32())
                guard length <= 1 << 20 else {
                    throw RFBError.malformedMessage("cursor of \(length) bytes")
                }
                // Each shape is its own zlib stream, so a bad one is skipped, not fatal.
                if let cursor = cursorCache.accept(
                    id: id,
                    width: Int(rectangle.width),
                    height: Int(rectangle.height),
                    hotspotX: Int(rectangle.x),
                    hotspotY: Int(rectangle.y),
                    deflated: length > 0 ? try await readExact(byteCount: length) : Data()
                ) {
                    KVMLog.rfb.info("RFB cursor shape \(id, privacy: .public): \(cursor.width, privacy: .public)x\(cursor.height, privacy: .public)")
                    onCursor(cursor)
                }
            case RFBEncoding.appleCursorPosition.rawValue:
                // The pointer's position in the header, no payload. We draw it where it is locally.
                break
            case RFBEncoding.appleMediaStream.rawValue:
                var lengthReader = RFBByteReader(try await readExact(byteCount: 2))
                try await handleMediaReply(try await readExact(byteCount: Int(try lengthReader.readUInt16())))
            case RFBEncoding.appleDisplayLayout.rawValue where mediaOffers != nil:
                var lengthReader = RFBByteReader(try await readExact(byteCount: 2))
                let payload = try await readExact(byteCount: Int(try lengthReader.readUInt16()))
                try await handleVirtualDisplayLayout(payload)
            case RFBEncoding.appleDisplayLayout.rawValue:
                var lengthReader = RFBByteReader(try await readExact(byteCount: 2))
                let payload = try await readExact(byteCount: Int(try lengthReader.readUInt16()))
                if let reported = Self.appleLayoutFramebufferSize(payload),
                   reported != (framebuffer.width, framebuffer.height) {
                    rectangles.removeAll(keepingCapacity: true)
                    try resizeFramebuffer(width: reported.width, height: reported.height)
                }
                // The layout itself answers any pending request, the opening full-screen
                // one included, so ask for the whole screen again.
                try await sendFullUpdateRequest(incremental: false)
                try await armApplePush(width: framebuffer.width, height: framebuffer.height)
            default:
                throw RFBError.unsupportedEncoding(rectangle.encoding)
            }
        }

        // High Performance's picture is the media stream; any pixels are stepped over.
        if rectangles.isEmpty || mediaOffers != nil { return }

        var resync = false
        try framebuffer.withLockedBuffer { writer in
            for entry in rectangles {
                switch entry {
                case .raw(let rect, let bytes):
                    try writer.applyRaw(rect: rect, bytes: bytes)
                case .copy(let rect, let sourceX, let sourceY):
                    try writer.applyCopyRect(rect: rect, sourceX: sourceX, sourceY: sourceY)
                case .zrle(let rect, let compressedData):
                    try zrleDecoder?.apply(rect: rect, compressedData: compressedData, to: writer)
                case .adaptive(let rect, let body):
                    guard let decoder = adaptiveDecoder else { continue }
                    let (x, y, w, h) = (Int(rect.x), Int(rect.y), Int(rect.width), Int(rect.height))
                    do {
                        if try decoder.decode(x: x, y: y, width: w, height: h, body: body) {
                            try writer.applyRaw(rect: rect, bytes: decoder.bgraBytes(x: x, y: y, width: w, height: h))
                        }
                    } catch {
                        // Later updates build on this one, so start the picture over.
                        KVMLog.rfb.error("RFB Adaptive rectangle did not decode: \(String(describing: error), privacy: .public)")
                        resync = true
                    }
                }
            }
        }
        if resync {
            try await sendFullUpdateRequest(incremental: false)
        }

        let sampleBuffer = try framebuffer.makeSampleBuffer(wireArrivalHostTime: wireArrivalHostTime)
        onSampleBuffer(sampleBuffer)
    }

    /// Like Apple's viewer: a pixel format at each layout, then the push re-armed. The first
    /// layout of the virtual display (flags bit 0) lets the stream be offered at its size.
    private func handleVirtualDisplayLayout(_ payload: Data) async throws {
        if let reported = Self.appleLayoutFramebufferSize(payload),
           reported != (framebuffer.width, framebuffer.height) {
            try resizeFramebuffer(width: reported.width, height: reported.height)
        }
        virtualDisplayShowing = Self.appleLayoutIsVirtualDisplay(payload)
        KVMLog.rfb.info("RFB High Performance layout: \(self.framebuffer.width, privacy: .public)x\(self.framebuffer.height, privacy: .public), virtual \(self.virtualDisplayShowing, privacy: .public)")
        try await send(RFBClientMessage.setPixelFormat(.bgra))
        try await armApplePush(width: framebuffer.width, height: framebuffer.height)
        try await offerMediaIfDue()
    }

    private func handleMediaReply(_ body: Data) async throws {
        switch try RFBAppleMedia.parseReply(body) {
        case .ports(let audio, let video):
            KVMLog.rfb.info("RFB media stream ports: audio \(audio, privacy: .public), video \(video, privacy: .public)")
            // Every display change, even to the size showing, ends with the ports named again.
            displayChangeOutstanding = false
            try openMediaLegs(audio: audio, video: video)
            mediaOfferDue = true
            try await offerMediaIfDue()
        case .answer:
            // The answer sometimes comes twice for one offer.
            guard mediaOfferOutstanding else { return }
            mediaOfferOutstanding = false
            KVMLog.rfb.info("RFB media stream answered")
            // Apple's viewer sends its encodings again after every answer.
            try await send(RFBClientMessage.setEncodings(preferredEncodings()))
            mediaAnswered = true
            try await resizeVirtualDisplayIfDue()
        case .error(let kind, let subCode):
            throw RFBError.mediaStreamRefused(kind: kind, subCode: subCode)
        case .other(let type):
            KVMLog.rfb.info("RFB media stream message \(type, privacy: .public) ignored")
        }
    }

    /// Bound before the offer goes out: the stream's first packets follow its answer closely.
    private func openMediaLegs(audio: UInt16, video: UInt16) throws {
        guard let mediaOffers, mediaReceiver.map({ $0.ports != (audio, video) }) ?? true else { return }
        mediaReceiver?.close()
        mediaReceiver = nil
        guard case .hostPort(let mac, _)? = connection?.currentPath?.remoteEndpoint else {
            throw RFBError.mediaStreamUnreachable("the Mac's address is unknown")
        }
        mediaReceiver = try RFBAppleMediaReceiver(
            offers: mediaOffers, mac: mac, ports: (audio, video), output: onMediaSampleBuffer,
            onSilence: { [weak self] in Task { await self?.mediaFellSilent(port: video) } },
            onOverwhelmed: { [weak self] reason in Task { await self?.mediaOverwhelmed(reason) } }
        )
        mediaReceiver?.setSoundMuted(soundMuted)
    }

    /// Silences High Performance's sound.
    public func setSoundMuted(_ muted: Bool) {
        soundMuted = muted
        mediaReceiver?.setSoundMuted(muted)
    }

    /// The viewer's window, in points on a screen of `scale`: High Performance sizes its
    /// virtual display to it.
    public func setWindowSize(_ window: CGSize, scale: CGFloat) async {
        guard window.width > 0, window.height > 0 else { return }
        wantedDisplay = RFBAppleMedia.virtualDisplaySize(window: window, scale: scale)
        do {
            try await resizeVirtualDisplayIfDue()
        } catch {
            KVMLog.rfb.error("RFB virtual display resize not sent: \(String(describing: error), privacy: .public)")
        }
    }

    /// One change at a time, and none while an offer is due or out: a change stops the
    /// stream, and the Mac's capture of the display it replaces may still be starting.
    /// The first goes even at the size showing, since it turns dynamic resolution on.
    private func resizeVirtualDisplayIfDue() async throws {
        guard let wanted = wantedDisplay, mediaAnswered, !displayChangeOutstanding,
              !mediaOfferDue, !mediaOfferOutstanding,
              sentDisplay.map({ $0 != wanted.pixels }) ?? true else { return }
        displayChangeOutstanding = true
        sentDisplay = wanted.pixels
        try await send(RFBClientMessage.appleSetDisplayConfiguration(
            pixels: wanted.pixels, points: wanted.points, dynamic: true
        ))
        KVMLog.rfb.info("RFB virtual display asked for \(wanted.points.width, privacy: .public)x\(wanted.points.height, privacy: .public) points, \(wanted.pixels.width, privacy: .public)x\(wanted.pixels.height, privacy: .public) pixels")
    }

    private func mediaFellSilent(port: UInt16) {
        KVMLog.rfb.error("RFB High Performance stream silent on UDP \(port, privacy: .public)")
        mediaFailure = .mediaStreamUnreachable("nothing arrived on UDP port \(port); a firewall may be blocking it")
        close()
    }

    /// Automatic gives way; High Performance chosen by hand carries on.
    private func mediaOverwhelmed(_ reason: String) {
        KVMLog.rfb.error("RFB High Performance link overwhelmed: \(reason, privacy: .public)")
        guard profile.fallsBackToStandard else { return }
        mediaFailure = .highPerformanceFallback(reason)
        close()
    }

    /// One offer per message 1, for the virtual display showing, and none while one is out.
    private func offerMediaIfDue() async throws {
        guard let mediaOffers, mediaOfferDue, virtualDisplayShowing, !mediaOfferOutstanding else { return }
        mediaOfferDue = false
        mediaOfferOutstanding = true
        mediaReceiver?.offered(width: framebuffer.width, height: framebuffer.height)
        try await send(try mediaOffers.configuration(width: framebuffer.width, height: framebuffer.height))
        KVMLog.rfb.info("RFB media stream offered at \(self.framebuffer.width, privacy: .public)x\(self.framebuffer.height, privacy: .public)")
    }

    private enum PendingRectangle {
        case raw(RFBRectangle, Data)
        case copy(RFBRectangle, UInt16, UInt16)
        case zrle(RFBRectangle, Data)
        case adaptive(RFBRectangle, [UInt8])
    }

    private func skipSetColourMapEntries() async throws {
        let header = try await readExact(byteCount: 5)
        var reader = RFBByteReader(header)
        try reader.skip(1)
        _ = try reader.readUInt16()
        let colorCount = Int(try reader.readUInt16())
        if colorCount > 0 {
            _ = try await readExact(byteCount: colorCount * 6)
        }
    }

    private func skipServerCutText() async throws {
        let header = try await readExact(byteCount: 7)
        var reader = RFBByteReader(header)
        try reader.skip(3)
        let length = Int(try reader.readUInt32())
        if length > 0 {
            _ = try await readExact(byteCount: length)
        }
    }

    private func handleServerFence() async throws {
        let data = try await readExact(byteCount: 8)
        var reader = RFBByteReader(data)
        try reader.skip(3)
        let flags = try reader.readUInt32()
        let length = Int(try reader.readUInt8())
        let payload = length > 0 ? try await readExact(byteCount: length) : Data()
        try await send(RFBClientMessage.clientFenceResponse(flags: flags, payload: payload))
    }

    private func sendFullUpdateRequest(incremental: Bool) async throws {
        try await send(makeFullUpdateRequest(incremental: incremental))
    }

    private func sendFullUpdateRequestImmediate(incremental: Bool) {
        writer.sendImmediately(makeFullUpdateRequest(incremental: incremental))
    }

    private func makeFullUpdateRequest(incremental: Bool) -> Data {
        RFBClientMessage.framebufferUpdateRequest(
            incremental: incremental,
            x: 0,
            y: 0,
            width: UInt16(max(0, min(Int(UInt16.max), framebuffer.width))),
            height: UInt16(max(0, min(Int(UInt16.max), framebuffer.height)))
        )
    }

    private func readReasonString() async throws -> String {
        let lengthData = try await readExact(byteCount: 4)
        var reader = RFBByteReader(lengthData)
        let length = Int(try reader.readUInt32())
        guard length > 0 else { return "unknown error" }
        let reasonData = try await readExact(byteCount: length)
        return String(data: reasonData, encoding: .utf8) ?? "unknown error"
    }

    private func readExact(byteCount: Int) async throws -> Data {
        guard let recordOpener else { return try await readRaw(byteCount: byteCount) }
        while openedBytes.count < byteCount {
            var length = RFBByteReader(try await readRaw(byteCount: 2))
            openedBytes += try recordOpener.open(try await readRaw(byteCount: Int(try length.readUInt16())))
        }
        let message = openedBytes.prefix(byteCount)
        openedBytes = openedBytes.dropFirst(byteCount)
        return Data(message)
    }

    private func readRaw(byteCount: Int) async throws -> Data {
        guard byteCount >= 0 else {
            throw RFBError.malformedMessage("negative read length")
        }
        guard byteCount > 0 else { return Data() }
        guard let connection else {
            throw RFBError.connectionClosed
        }

        var result = Data()
        while result.count < byteCount {
            let remaining = byteCount - result.count
            let chunk = try await receive(connection: connection, byteCount: remaining)
            guard !chunk.isEmpty else {
                throw RFBError.connectionClosed
            }
            result.append(chunk)
            // Any bytes count: on a slow link one large update can take seconds to arrive.
            watchdog?.frameArrived()
        }
        return result
    }

    private func receive(connection: NWConnection, byteCount: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let resumeBox = RFBDataContinuationBox(continuation: continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: byteCount) { data, _, isComplete, error in
                if let error {
                    resumeBox.resume(.failure(error))
                    return
                }
                if let data, !data.isEmpty {
                    resumeBox.resume(.success(data))
                    return
                }
                if isComplete {
                    resumeBox.resume(.failure(RFBError.connectionClosed))
                    return
                }
                resumeBox.resume(.success(Data()))
            }
            if let receiveTimeoutSeconds {
                queue.asyncAfter(deadline: .now() + receiveTimeoutSeconds) {
                    resumeBox.resume(.failure(RFBError.timeout("waiting for RFB handshake data")))
                }
            }
        }
    }

    private func send(_ data: Data) async throws {
        try await writer.send(data)
    }

}

private final class RFBConnectionWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NWConnection?
    /// Seals every message once the record layer is up. Sealing and handing the bytes to
    /// the connection happen under one lock, so the chain follows the order on the wire.
    private var sealer: RFBAppleRecordSealer?

    func startSealing(keys: RFBAppleRecordKeys) throws {
        let sealer = try RFBAppleRecordSealer(keys: keys)
        lock.lock()
        self.sealer = sealer
        lock.unlock()
    }

    func setConnection(_ connection: NWConnection) {
        lock.lock()
        self.connection = connection
        lock.unlock()
    }

    func close() {
        lock.lock()
        let connection = connection
        self.connection = nil
        lock.unlock()
        connection?.cancel()
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue(data) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Fire-and-forget send: queues the bytes into NWConnection and returns
    /// immediately. The optional completion fires from NWConnection's
    /// `.contentProcessed` callback so callers that genuinely need to know
    /// when the kernel acknowledged the write (the LatencyBench) can still
    /// observe it without blocking the input path.
    func sendImmediately(_ data: Data, completion: (@Sendable (Error?) -> Void)? = nil) {
        enqueue(data) { error in
            if let error {
                KVMLog.rfb.error("RFB send failed: \(error.localizedDescription, privacy: .public)")
            }
            completion?(error)
        }
    }

    private func enqueue(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let connection else {
            completion(RFBError.connectionClosed)
            return
        }
        let wire: Data
        do {
            wire = try sealer?.seal(data) ?? data
        } catch {
            completion(error)
            return
        }
        connection.send(content: wire, completion: .contentProcessed { completion($0) })
    }
}

private final class RFBInputSender: @unchecked Sendable {
    private let lock = NSLock()
    private let inputEchoUpdateRequester: RFBInputEchoUpdateRequester
    private var previousKeyboardReport = HIDKeyboardReport()
    private var framebufferWidth = 0
    private var framebufferHeight = 0
    private var cgButtonOrder = false

    init(inputEchoUpdatePolicy: RFBInputEchoUpdatePolicy) {
        self.inputEchoUpdateRequester = RFBInputEchoUpdateRequester(policy: inputEchoUpdatePolicy)
    }

    func useCGButtonOrder() {
        lock.lock()
        cgButtonOrder = true
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        previousKeyboardReport = HIDKeyboardReport()
        lock.unlock()
    }

    func updateFramebufferSize(width: Int, height: Int) {
        lock.lock()
        framebufferWidth = width
        framebufferHeight = height
        lock.unlock()
        inputEchoUpdateRequester.updateFramebufferSize(width: width, height: height)
    }

    /// Synchronously builds the wire bytes for the report's transitions
    /// (plus an optional echo update request) and hands them to the writer
    /// as a single fire-and-forget send. No drain task, no per-transition
    /// awaits — the caller's main-thread call now reaches NWConnection with
    /// only a lock acquire and a single `connection.send` between the input
    /// event and the network framework.
    func sendKeyboardReport(
        _ report: HIDKeyboardReport,
        writer: RFBConnectionWriter,
        onDrained: (@Sendable () -> Void)? = nil
    ) {
        lock.lock()
        let transitions: [HIDUsageToX11Keysym.KeyTransition]
        if report == previousKeyboardReport {
            transitions = HIDUsageToX11Keysym.repeatTransitions(for: report)
        } else {
            transitions = HIDUsageToX11Keysym.transitions(from: previousKeyboardReport, to: report)
        }
        previousKeyboardReport = report
        lock.unlock()

        guard !transitions.isEmpty else {
            onDrained?()
            return
        }

        var data = Data()
        data.reserveCapacity(transitions.count * 8 + 10)
        for transition in transitions {
            data.append(RFBClientMessage.keyEvent(down: transition.isDown, keysym: transition.keysym))
        }
        if let echoRequest = inputEchoUpdateRequester.updateRequestAfterTransitions(transitions) {
            data.append(echoRequest.data)
        }

        writer.sendImmediately(data) { _ in
            onDrained?()
        }
    }

    func sendMouseReport(_ report: HIDMouseAbsoluteReport, writer: RFBConnectionWriter) {
        let size = framebufferSize()

        guard size.width > 0, size.height > 0 else { return }
        let x = RFBClient.rfbCoordinate(from: report.x, upperBound: size.width)
        let y = RFBClient.rfbCoordinate(from: report.y, upperBound: size.height)
        lock.lock()
        let cgButtonOrder = self.cgButtonOrder
        lock.unlock()
        let baseMask = RFBClient.rfbButtonMask(from: report.buttons, cgButtonOrder: cgButtonOrder)

        var data = Data()
        if report.wheel == 0 {
            data.append(RFBClientMessage.pointerEvent(buttonMask: baseMask, x: x, y: y))
        } else {
            let wheelMask: UInt8 = report.wheel > 0 ? 0x08 : 0x10
            let notches = abs(Int(report.wheel))
            data.reserveCapacity(notches * 12)
            for _ in 0..<notches {
                data.append(RFBClientMessage.pointerEvent(buttonMask: baseMask | wheelMask, x: x, y: y))
                data.append(RFBClientMessage.pointerEvent(buttonMask: baseMask, x: x, y: y))
            }
        }

        writer.sendImmediately(data)
    }

    private func framebufferSize() -> (width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (framebufferWidth, framebufferHeight)
    }
}

final class RFBInputEchoUpdateRequester: @unchecked Sendable {
    struct Request: Equatable {
        let data: Data
    }

    private let lock = NSLock()
    private let policy: RFBInputEchoUpdatePolicy
    private var framebufferWidth = 0
    private var framebufferHeight = 0
    private var lastRequestUptimeNanoseconds: UInt64?

    init(policy: RFBInputEchoUpdatePolicy) {
        self.policy = policy
    }

    func updateFramebufferSize(width: Int, height: Int) {
        lock.lock()
        framebufferWidth = width
        framebufferHeight = height
        lock.unlock()
    }

    func updateRequestAfterKeyboardEvent(
        isKeyDown: Bool,
        nowUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Request? {
        guard case .keyboard(_, let trigger) = policy else { return nil }
        guard trigger.matches(isKeyDown: isKeyDown) else { return nil }
        return makeRequestIfWithinThrottle(nowUptimeNanoseconds: nowUptimeNanoseconds)
    }

    /// Single-call variant for the batched send path: if any of the report's
    /// transitions matches the trigger and the throttle allows, returns one
    /// request to be appended to the keystroke's outgoing TCP segment. This
    /// keeps the keyEvent bytes and the framebuffer-update-request bytes in
    /// the same packet so Apple Screen Sharing sees both in a single poll.
    func updateRequestAfterTransitions(
        _ transitions: [HIDUsageToX11Keysym.KeyTransition],
        nowUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Request? {
        guard case .keyboard(_, let trigger) = policy else { return nil }
        guard transitions.contains(where: { trigger.matches(isKeyDown: $0.isDown) }) else { return nil }
        return makeRequestIfWithinThrottle(nowUptimeNanoseconds: nowUptimeNanoseconds)
    }

    private func makeRequestIfWithinThrottle(nowUptimeNanoseconds: UInt64) -> Request? {
        lock.lock()
        defer { lock.unlock() }

        guard case .keyboard(let minimumInterval, _) = policy else { return nil }
        guard framebufferWidth > 0, framebufferHeight > 0 else { return nil }

        let throttleNanoseconds = Self.nanoseconds(for: minimumInterval)
        if let lastRequestUptimeNanoseconds,
           nowUptimeNanoseconds >= lastRequestUptimeNanoseconds,
           nowUptimeNanoseconds - lastRequestUptimeNanoseconds < throttleNanoseconds {
            return nil
        }

        lastRequestUptimeNanoseconds = nowUptimeNanoseconds
        return Request(
            data: RFBClientMessage.framebufferUpdateRequest(
                incremental: true,
                x: 0,
                y: 0,
                width: UInt16(max(0, min(Int(UInt16.max), framebufferWidth))),
                height: UInt16(max(0, min(Int(UInt16.max), framebufferHeight)))
            )
        )
    }

    private static func nanoseconds(for interval: TimeInterval) -> UInt64 {
        let nanoseconds = max(0, interval) * 1_000_000_000
        guard nanoseconds < Double(UInt64.max) else { return UInt64.max }
        return UInt64(nanoseconds.rounded(.up))
    }
}

private extension RFBInputEchoUpdateTrigger {
    func matches(isKeyDown: Bool) -> Bool {
        switch self {
        case .keyDown:
            return isKeyDown
        case .keyUp:
            return !isKeyDown
        case .any:
            return true
        }
    }
}

private extension NWEndpoint.Port {
    static let rfb = NWEndpoint.Port(rawValue: 5900)!
}

private final class RFBReadyContinuationBox: @unchecked Sendable {
    private let continuation: CheckedContinuation<Void, Error>
    private let lock = NSLock()
    private var didResume = false

    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<Void, Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()

        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}

private final class RFBDataContinuationBox: @unchecked Sendable {
    private let continuation: CheckedContinuation<Data, Error>
    private let lock = NSLock()
    private var didResume = false

    init(continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<Data, Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()

        switch result {
        case .success(let data):
            continuation.resume(returning: data)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
