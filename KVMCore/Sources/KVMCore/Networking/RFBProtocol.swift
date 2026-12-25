import Foundation

public enum RFBError: Error, LocalizedError, Equatable {
    case invalidProtocolVersion(String)
    case unsupportedProtocolVersion(String)
    case securityTypeUnavailable(RFBSecurityPreference, [RFBSecurityType])
    case authenticationFailed(String)
    case malformedMessage(String)
    case unsupportedEncoding(Int32)
    case timeout(String)
    case connectionClosed
    case stalled
    /// The Mac's media-stream error (message 3).
    case mediaStreamRefused(kind: UInt32, subCode: UInt32)
    case mediaStreamUnreachable(String)
    /// Automatic is giving way to Standard, for the reason given.
    case highPerformanceFallback(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProtocolVersion(let version):
            return "Invalid RFB protocol version '\(version)'."
        case .unsupportedProtocolVersion(let version):
            return "Unsupported RFB protocol version '\(version)'."
        case .securityTypeUnavailable(let preference, let offered):
            let names = offered.map(\.displayName).joined(separator: ", ")
            return "The server does not offer \(preference.displayName) authentication. Offered: \(names.isEmpty ? "none" : names)."
        case .authenticationFailed(let message):
            return "RFB authentication failed: \(message)"
        case .malformedMessage(let message):
            return "Malformed RFB message: \(message)"
        case .unsupportedEncoding(let encoding):
            return "Unsupported RFB encoding \(encoding)."
        case .timeout(let operation):
            return "Timed out while \(operation)."
        case .connectionClosed:
            return "The RFB connection closed."
        case .stalled:
            return "The RFB server stopped responding."
        case .mediaStreamRefused(1, 1):
            return "Another viewer is using High Performance mode on this Mac. Close it, or connect in Standard mode."
        case .mediaStreamRefused(let kind, let subCode):
            return "The Mac refused the High Performance stream (error \(kind).\(subCode))."
        case .highPerformanceFallback(let reason):
            return "High Performance gave way to Standard: \(reason)."
        case .mediaStreamUnreachable(let reason):
            return "Could not open the High Performance stream: \(reason). Connect in Standard mode."
        }
    }
}

extension RFBError {
    /// Why the High Performance stream failed, when this error is the stream's.
    var mediaStreamReason: String? {
        switch self {
        case .mediaStreamUnreachable(let reason): return reason
        case .mediaStreamRefused(1, 1): return "another viewer is using it on this Mac"
        case .mediaStreamRefused(let kind, let subCode): return "the Mac refused it (error \(kind).\(subCode))"
        default: return nil
        }
    }
}

public struct RFBProtocolVersion: Equatable, Sendable {
    public let major: Int
    public let minor: Int

    public static let v3_8 = RFBProtocolVersion(major: 3, minor: 8)
    public static let v3_889 = RFBProtocolVersion(major: 3, minor: 889)

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    public init(greeting: Data) throws {
        guard greeting.count == 12, let text = String(data: greeting, encoding: .ascii) else {
            throw RFBError.invalidProtocolVersion("<non-ascii>")
        }
        guard text.hasPrefix("RFB "), text.hasSuffix("\n") else {
            throw RFBError.invalidProtocolVersion(text)
        }
        let version = text.dropFirst(4).dropLast()
        let parts = version.split(separator: ".")
        guard
            parts.count == 2,
            let major = Int(parts[0]),
            let minor = Int(parts[1])
        else {
            throw RFBError.invalidProtocolVersion(text)
        }
        self.major = major
        self.minor = minor
    }

    public var wireData: Data {
        Data(String(format: "RFB %03d.%03d\n", major, minor).utf8)
    }
}

public enum RFBSecurityType: UInt8, Equatable, Sendable {
    case invalid = 0
    case none = 1
    case vncAuthentication = 2
    case appleDiffieHellman30 = 30
    case appleSecurity33 = 33
    case appleSecurity35 = 35
    case appleSecurity36 = 36

    public var displayName: String {
        switch self {
        case .invalid: return "Invalid"
        case .none: return "None"
        case .vncAuthentication: return "VNC password"
        case .appleDiffieHellman30:
            return "Apple Diffie-Hellman"
        case .appleSecurity33, .appleSecurity35, .appleSecurity36:
            return "Apple security type \(rawValue)"
        }
    }

    public var isAppleDiffieHellman: Bool {
        switch self {
        case .appleDiffieHellman30:
            return true
        default:
            return false
        }
    }
}

public enum RFBSecurityPreference: Equatable, Sendable {
    case appleScreenSharing
    case vnc

    public var displayName: String {
        switch self {
        case .appleScreenSharing: return "Apple Screen Sharing"
        case .vnc: return "VNC password"
        }
    }

    public func choose(from offered: [RFBSecurityType]) throws -> RFBSecurityType {
        switch self {
        case .appleScreenSharing:
            for type in [
                RFBSecurityType.appleDiffieHellman30,
                .vncAuthentication
            ] {
                if offered.contains(type) { return type }
            }
        case .vnc:
            if offered.contains(.vncAuthentication) { return .vncAuthentication }
        }
        throw RFBError.securityTypeUnavailable(self, offered)
    }
}

public struct RFBSessionProfile: Equatable, Sendable {
    public let securityPreference: RFBSecurityPreference
    public let inputEchoUpdatePolicy: RFBInputEchoUpdatePolicy
    public let usesContinuousUpdates: Bool
    public let framebufferPollInterval: TimeInterval?
    public let pixelFormat: RFBPixelFormat
    /// Speak Apple's RFB 3.889 and arm `AutoFrameBufferUpdate` at this interval, so the
    /// Mac pushes changes instead of answering one request per update. Nil keeps RFB 3.8.
    public let applePushIntervalMicros: UInt32?
    /// On 3.889, ask for Apple's Adaptive tiles, a fraction of ZRLE's bytes.
    public let usesAppleAdaptive: Bool
    /// On 3.889, Apple's High Performance mode: a virtual display, and its picture and
    /// sound as a media stream rather than RFB pixels.
    public let usesAppleHighPerformance: Bool
    /// Automatic's High Performance: when the link can't carry it, the session ends with
    /// `highPerformanceFallback`, and starts again in Standard.
    public let fallsBackToStandard: Bool

    /// Apple Screen Sharing's server only emits framebuffer updates in
    /// response to a client `FramebufferUpdateRequest`, and (verified
    /// empirically against the live server) ignores or refuses the
    /// standard `EnableContinuousUpdates` extension — sending message
    /// 150 stops the server from delivering further updates on that
    /// connection. We also verified that pumping background FBURs at
    /// 30 Hz did **not** lower `inputToWireArrival` (`min` shifted from
    /// 45 ms→40 ms but `p50` stayed at ~400 ms), and it overloaded the
    /// decoder (`wireToPresented` p99 went from 25 ms → 277 ms). The
    /// floor here is the server's internal capture cadence.
    ///
    /// Apple's own push is `AutoFrameBufferUpdate` in its RFB 3.889 dialect: the Mac
    /// sends changes without a request per update, so an animating screen is no longer
    /// held to one update per round trip. Paced at 33 ms rather than Apple's 0, which
    /// zDesk measured starving input on a client slower to drain than the Mac captures.
    public static let appleScreenSharing = RFBSessionProfile(
        securityPreference: .appleScreenSharing,
        inputEchoUpdatePolicy: .keyboard(minimumInterval: 0.025, trigger: .any),
        usesContinuousUpdates: false,
        framebufferPollInterval: nil,
        pixelFormat: .rgb565,
        applePushIntervalMicros: 33_333,
        usesAppleAdaptive: true
    )

    /// High Performance: the Mac sends no RFB pixels, so neither Adaptive nor ZRLE is drawn.
    public static let appleHighPerformance = RFBSessionProfile(
        securityPreference: .appleScreenSharing,
        inputEchoUpdatePolicy: .disabled,
        applePushIntervalMicros: 33_333,
        usesAppleHighPerformance: true
    )

    /// Automatic: High Performance, giving way to Standard when the link can't carry it.
    public static let appleAutomatic = RFBSessionProfile(
        securityPreference: .appleScreenSharing,
        inputEchoUpdatePolicy: .disabled,
        applePushIntervalMicros: 33_333,
        usesAppleHighPerformance: true,
        fallsBackToStandard: true
    )

    public static func apple(_ mode: Device.AppleScreenSharingMode) -> RFBSessionProfile {
        switch mode {
        case .automatic: return .appleAutomatic
        case .highPerformance: return .appleHighPerformance
        case .standard: return .appleScreenSharing
        }
    }

    /// The profile a connection starts with: Automatic starts in Standard for a while after
    /// giving way, so the Mac's windows aren't moved to the virtual display and back on
    /// every reconnect.
    public func starting(fellBackRecently: Bool) -> RFBSessionProfile {
        fallsBackToStandard && fellBackRecently ? .appleScreenSharing : self
    }

    public static let vnc = RFBSessionProfile(
        securityPreference: .vnc
    )

    public init(
        securityPreference: RFBSecurityPreference,
        inputEchoUpdatePolicy: RFBInputEchoUpdatePolicy = .disabled,
        usesContinuousUpdates: Bool = false,
        framebufferPollInterval: TimeInterval? = nil,
        pixelFormat: RFBPixelFormat = .bgra,
        applePushIntervalMicros: UInt32? = nil,
        usesAppleAdaptive: Bool = false,
        usesAppleHighPerformance: Bool = false,
        fallsBackToStandard: Bool = false
    ) {
        self.securityPreference = securityPreference
        self.inputEchoUpdatePolicy = inputEchoUpdatePolicy
        self.usesContinuousUpdates = usesContinuousUpdates
        self.framebufferPollInterval = framebufferPollInterval
        self.pixelFormat = pixelFormat
        self.applePushIntervalMicros = applePushIntervalMicros
        self.usesAppleAdaptive = usesAppleAdaptive
        self.usesAppleHighPerformance = usesAppleHighPerformance
        self.fallsBackToStandard = fallsBackToStandard
    }
}

public enum RFBInputEchoUpdatePolicy: Equatable, Sendable {
    case disabled
    case keyboard(minimumInterval: TimeInterval, trigger: RFBInputEchoUpdateTrigger)
}

public enum RFBInputEchoUpdateTrigger: Equatable, Sendable {
    case keyDown
    case keyUp
    case any
}

public struct RFBPixelFormat: Equatable, Sendable {
    public var bitsPerPixel: UInt8
    public var depth: UInt8
    public var bigEndianFlag: UInt8
    public var trueColorFlag: UInt8
    public var redMax: UInt16
    public var greenMax: UInt16
    public var blueMax: UInt16
    public var redShift: UInt8
    public var greenShift: UInt8
    public var blueShift: UInt8

    public static let bgra = RFBPixelFormat(
        bitsPerPixel: 32,
        depth: 24,
        bigEndianFlag: 0,
        trueColorFlag: 1,
        redMax: 255,
        greenMax: 255,
        blueMax: 255,
        redShift: 16,
        greenShift: 8,
        blueShift: 0
    )

    /// Two bytes a pixel instead of four (three in ZRLE): about a third less to send on a
    /// slow link, at the cost of some colour banding.
    public static let rgb565 = RFBPixelFormat(
        bitsPerPixel: 16,
        depth: 16,
        bigEndianFlag: 0,
        trueColorFlag: 1,
        redMax: 31,
        greenMax: 63,
        blueMax: 31,
        redShift: 11,
        greenShift: 5,
        blueShift: 0
    )

    /// ZRLE sends 32 bpp true colour of depth ≤ 24 as 3-byte CPIXELs; otherwise whole pixels.
    var zrleBytesPerCPixel: Int {
        bitsPerPixel == 32 && depth <= 24 ? 3 : Int(bitsPerPixel) / 8
    }

    /// Expands one little-endian RGB565 pixel to 8-bit (blue, green, red).
    static func bgr(fromRGB565 low: UInt8, _ high: UInt8) -> (UInt8, UInt8, UInt8) {
        let pixel = UInt16(low) | UInt16(high) << 8
        let r = UInt8(pixel >> 11), g = UInt8((pixel >> 5) & 0x3F), b = UInt8(pixel & 0x1F)
        return (b << 3 | b >> 2, g << 2 | g >> 4, r << 3 | r >> 2)
    }

    static func bgraBytes(fromRGB565 data: Data) -> Data {
        var output = Data(capacity: data.count * 2)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            let (b, g, r) = bgr(fromRGB565: data[index], data[index + 1])
            output.append(contentsOf: [b, g, r, 0])
            index += 2
        }
        return output
    }

    public var wireData: Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(bitsPerPixel)
        writer.writeUInt8(depth)
        writer.writeUInt8(bigEndianFlag)
        writer.writeUInt8(trueColorFlag)
        writer.writeUInt16(redMax)
        writer.writeUInt16(greenMax)
        writer.writeUInt16(blueMax)
        writer.writeUInt8(redShift)
        writer.writeUInt8(greenShift)
        writer.writeUInt8(blueShift)
        writer.writePadding(count: 3)
        return writer.data
    }

    public init(
        bitsPerPixel: UInt8,
        depth: UInt8,
        bigEndianFlag: UInt8,
        trueColorFlag: UInt8,
        redMax: UInt16,
        greenMax: UInt16,
        blueMax: UInt16,
        redShift: UInt8,
        greenShift: UInt8,
        blueShift: UInt8
    ) {
        self.bitsPerPixel = bitsPerPixel
        self.depth = depth
        self.bigEndianFlag = bigEndianFlag
        self.trueColorFlag = trueColorFlag
        self.redMax = redMax
        self.greenMax = greenMax
        self.blueMax = blueMax
        self.redShift = redShift
        self.greenShift = greenShift
        self.blueShift = blueShift
    }

    public init(reader: inout RFBByteReader) throws {
        bitsPerPixel = try reader.readUInt8()
        depth = try reader.readUInt8()
        bigEndianFlag = try reader.readUInt8()
        trueColorFlag = try reader.readUInt8()
        redMax = try reader.readUInt16()
        greenMax = try reader.readUInt16()
        blueMax = try reader.readUInt16()
        redShift = try reader.readUInt8()
        greenShift = try reader.readUInt8()
        blueShift = try reader.readUInt8()
        try reader.skip(3)
    }
}

public enum RFBEncoding: Int32, Sendable {
    case raw = 0
    case copyRect = 1
    case zrle = 16
    case desktopSize = -223
    case lastRect = -224
    case fence = -312
    case continuousUpdates = -313
    /// Apple 3.889: the Mac reports its displays, and a layout change disarms push.
    /// Apple 3.889: the pointer's position in the rectangle header, no payload.
    case appleCursorPosition = 0x44c
    /// Apple 3.889 Adaptive: 8×8 DCT tiles, coarse first and refined after.
    case appleAdaptive = 0x3f3
    /// Apple 3.889 High Performance: the picture comes as a media stream, and the Mac's
    /// replies to its negotiation as rectangles of this encoding.
    case appleMediaStream = 1010
    case appleDisplayInfo = 0x44d
    /// Apple 3.889 cursor shapes: stored once by id, then re-selected.
    case appleCursor = 0x450
    case appleDisplayLayout = 0x451
}

public enum RFBClientMessage {
    private static let fenceRequestFlag: UInt32 = 1 << 31

    public static func setPixelFormat(_ pixelFormat: RFBPixelFormat = .bgra) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(0)
        writer.writePadding(count: 3)
        writer.writeData(pixelFormat.wireData)
        return writer.data
    }

    public static func setEncodings(_ encodings: [RFBEncoding]) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(2)
        writer.writePadding(count: 1)
        writer.writeUInt16(UInt16(encodings.count))
        for encoding in encodings {
            writer.writeInt32(encoding.rawValue)
        }
        return writer.data
    }

    // Apple's RFB 3.889 messages, as measured by zDesk (MIT) against macOS 26.

    /// `ViewerInfo` (0x21): Screen Sharing 6.1 on macOS 26.6.2, plus the server-message
    /// bitmap Apple's viewer sends. A mis-sized body hangs the Mac.
    public static let appleViewerInfo: Data = {
        var bytes = [UInt8](repeating: 0, count: 66)
        bytes[0] = 0x21
        bytes[3] = 62
        bytes[5] = 1
        bytes[9] = 2
        bytes[13] = 6
        bytes[17] = 1
        bytes[25] = 26
        bytes[29] = 6
        bytes[33] = 2
        bytes[34] = 0xb0
        bytes[36] = 0x0c
        bytes[37] = 0x03
        bytes[38] = 0x90
        bytes[44] = 0x40
        return Data(bytes)
    }()

    /// `SetMode` (0x0a) control.
    public static let appleSetModeControl = Data([0x0a, 0, 0, 1])

    /// `SetEncryption` (0x12) command 1, AES-128: the Mac draws a key and sends the rekey.
    /// Apple's viewer's bytes verbatim.
    public static let appleSetEncryptionStart = Data([0x12, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1])
    /// `SetEncryption` command 2, argument 1: the Mac decrypts what it receives after the rekey.
    public static let appleDecryptInbound = Data([0x12, 0, 0, 2, 0, 1, 0, 0])

    /// `AutoFrameBufferUpdate` (0x09): the Mac pushes changes in the rectangle at most
    /// once per interval, with no request per update. A layout change disarms it.
    /// `SetDisplayConfiguration` (`0x1d`) for one virtual display, with Apple's viewer's
    /// five-mode table: mode 0 is the one asked for, and the presets reach the 3840×2160
    /// maximum, which caps every later resize. The Mac creates no display without a
    /// physical size, given at 264 dpi. `dynamic` turns on dynamic resolution; Apple's
    /// viewer opens without it.
    static func appleSetDisplayConfiguration(
        pixels: (width: Int, height: Int), points: (width: Int, height: Int), dynamic: Bool
    ) -> Data {
        let modes = [(pixels.width, pixels.height, points.width, points.height),
                     (2880, 1800, 1440, 900), (3840, 2160, 1920, 1080),
                     (2880, 1620, 1440, 810), (2624, 1696, 1312, 848)]
        let maxWidth = modes.map(\.0).max()!, maxHeight = modes.map(\.1).max()!
        let descriptorLength = 0x9c + modes.count * 0x1c
        var writer = RFBByteWriter()
        writer.writeUInt8(0x1d)
        writer.writePadding(count: 1)
        writer.writeUInt16(UInt16(8 + descriptorLength))
        writer.writeUInt16(1) // version
        writer.writeUInt16(1) // displays
        writer.writeUInt32(0)
        writer.writeUInt16(UInt16(descriptorLength))
        var name = Data("Screen Sharing Virtual Display".utf8)
        name.count = 120
        writer.writeData(name)
        writer.writeUInt32(dynamic ? 1 : 0)
        writer.writeUInt32(0) // display type
        let millimetres = { (pixels: Int) in Float(Double(pixels) * 25.4 / 264).bitPattern }
        writer.writeUInt32(millimetres(maxWidth))
        writer.writeUInt32(millimetres(maxHeight))
        writer.writeUInt32(UInt32(maxWidth))
        writer.writeUInt32(UInt32(maxHeight))
        writer.writeUInt16(0) // current mode
        writer.writeUInt16(0) // preferred mode
        writer.writeUInt32(7) // rotations, as captured
        writer.writeUInt16(UInt16(modes.count))
        for (pixelWidth, pixelHeight, pointWidth, pointHeight) in modes {
            for value in [pixelWidth, pixelHeight, pointWidth, pointHeight] {
                writer.writeUInt32(UInt32(value))
            }
            let refresh = Double(60).bitPattern
            writer.writeUInt32(UInt32(refresh >> 32))
            writer.writeUInt32(UInt32(truncatingIfNeeded: refresh))
            writer.writeUInt32(0) // mode flags
        }
        return writer.data
    }

    public static func appleAutoFramebufferUpdate(intervalMicros: UInt32, width: UInt16, height: UInt16) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(0x09)
        writer.writePadding(count: 1)
        writer.writeUInt16(1)
        writer.writeUInt32(intervalMicros)
        writer.writeUInt16(0)
        writer.writeUInt16(0)
        writer.writeUInt16(width)
        writer.writeUInt16(height)
        return writer.data
    }

    public static func framebufferUpdateRequest(incremental: Bool, x: UInt16, y: UInt16, width: UInt16, height: UInt16) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(3)
        writer.writeUInt8(incremental ? 1 : 0)
        writer.writeUInt16(x)
        writer.writeUInt16(y)
        writer.writeUInt16(width)
        writer.writeUInt16(height)
        return writer.data
    }

    public static func keyEvent(down: Bool, keysym: UInt32) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(4)
        writer.writeUInt8(down ? 1 : 0)
        writer.writePadding(count: 2)
        writer.writeUInt32(keysym)
        return writer.data
    }

    public static func pointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(5)
        writer.writeUInt8(buttonMask)
        writer.writeUInt16(x)
        writer.writeUInt16(y)
        return writer.data
    }

    public static func clientFenceResponse(flags: UInt32, payload: Data) throws -> Data {
        guard payload.count <= 64 else {
            throw RFBError.malformedMessage("RFB fence payload is too large")
        }

        var writer = RFBByteWriter()
        writer.writeUInt8(248)
        writer.writePadding(count: 3)
        writer.writeUInt32(flags & ~fenceRequestFlag)
        writer.writeUInt8(UInt8(payload.count))
        writer.writeData(payload)
        return writer.data
    }

    /// `EnableContinuousUpdates` from the RFB Community Protocol Extensions.
    /// When `enable` is true, the server pushes `FramebufferUpdate` messages
    /// for the requested rectangle without waiting for a corresponding
    /// `FramebufferUpdateRequest`, removing one network round-trip from
    /// every server-to-client update on Apple Screen Sharing.
    public static func enableContinuousUpdates(
        enable: Bool,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var writer = RFBByteWriter()
        writer.writeUInt8(150)
        writer.writeUInt8(enable ? 1 : 0)
        writer.writeUInt16(x)
        writer.writeUInt16(y)
        writer.writeUInt16(width)
        writer.writeUInt16(height)
        return writer.data
    }
}

public struct RFBRectangle: Equatable, Sendable {
    public var x: UInt16
    public var y: UInt16
    public var width: UInt16
    public var height: UInt16
    public var encoding: Int32

    public init(x: UInt16, y: UInt16, width: UInt16, height: UInt16, encoding: Int32) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.encoding = encoding
    }

    public init(reader: inout RFBByteReader) throws {
        x = try reader.readUInt16()
        y = try reader.readUInt16()
        width = try reader.readUInt16()
        height = try reader.readUInt16()
        encoding = try reader.readInt32()
    }
}

public struct RFBByteReader {
    private let bytes: Data
    private var offset: Int

    public init(_ data: Data) {
        self.bytes = data
        self.offset = data.startIndex
    }

    public var remainingCount: Int { bytes.endIndex - offset }
    public var isAtEnd: Bool { remainingCount == 0 }

    public mutating func readUInt8() throws -> UInt8 {
        guard remainingCount >= 1 else { throw RFBError.malformedMessage("expected UInt8") }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func readUInt16() throws -> UInt16 {
        let high = UInt16(try readUInt8())
        let low = UInt16(try readUInt8())
        return (high << 8) | low
    }

    public mutating func readUInt32() throws -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            value = (value << 8) | UInt32(try readUInt8())
        }
        return value
    }

    public mutating func readInt32() throws -> Int32 {
        Int32(bitPattern: try readUInt32())
    }

    public mutating func readData(count: Int) throws -> Data {
        guard count >= 0, remainingCount >= count else {
            throw RFBError.malformedMessage("expected \(count) bytes")
        }
        let start = offset
        offset += count
        return bytes[start..<offset]
    }

    public mutating func readString(count: Int) throws -> String {
        let data = try readData(count: count)
        guard let string = String(data: data, encoding: .utf8) else {
            throw RFBError.malformedMessage("invalid UTF-8 string")
        }
        return string
    }

    public mutating func skip(_ count: Int) throws {
        guard count >= 0, remainingCount >= count else {
            throw RFBError.malformedMessage("expected \(count) bytes")
        }
        offset += count
    }
}

public struct RFBByteWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeUInt16(_ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    public mutating func writeUInt32(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    public mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    public mutating func writePadding(count: Int) {
        data.append(contentsOf: repeatElement(UInt8(0), count: count))
    }

    public mutating func writeData(_ value: Data) {
        data.append(value)
    }
}
