import Foundation

public enum NanoKVMError: Error, LocalizedError, Equatable {
    case invalidURL
    case unexpectedStatus(Int)
    case serverError(code: Int, message: String)
    case decodingFailed(String)
    case missingToken

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL."
        case .unexpectedStatus(let code): return "Server returned HTTP \(code)."
        case .serverError(let code, let message): return "NanoKVM error \(code): \(message)"
        case .decodingFailed(let s): return "Decoding failed: \(s)"
        case .missingToken: return "Not authenticated."
        }
    }
}

/// REST client for the subset of NanoKVM endpoints this app uses.
///
/// All NanoKVM responses follow `{code: Int, msg: String, data: T}` where
/// `code == 0` means success. Field names in request bodies are lowerCamelCase
/// JSON; the Gin backend's case-insensitive JSON binder accepts them.
public actor NanoKVMClient: KVMFirmwareUpdater {
    public let device: Device
    private let session: URLSessionProtocol
    public private(set) var token: String?

    public init(device: Device, session: URLSessionProtocol = URLSession.shared) {
        self.device = device
        self.session = session
    }

    public func setToken(_ token: String?) { self.token = token }

    // MARK: - Endpoints

    public func login(password: String) async throws {
        struct Req: Encodable { let username: String; let password: String }
        struct Rsp: Decodable { let token: String }
        let encryptedPassword = try NanoKVMPasswordEncryptor.encrypt(password)
        let body = try JSONEncoder().encode(Req(username: device.username, password: encryptedPassword))
        let (rsp, response): (Rsp?, HTTPURLResponse) = try await exchange(
            method: "POST", path: "/api/auth/login", body: body, authenticated: false, timeout: 60
        )
        // Older firmware returns the token in `data`; newer firmware sets it only as the session
        // cookie, which every later request and socket already sends.
        let token = rsp?.token ?? Self.sessionCookie(in: response)
        guard let token, !token.isEmpty else { throw NanoKVMError.missingToken }
        self.token = token
    }

    private static func sessionCookie(in response: HTTPURLResponse) -> String? {
        guard let url = response.url else { return nil }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { headers, field in
            if let key = field.key as? String, let value = field.value as? String { headers[key] = value }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            .first { $0.name == "nano-kvm-token" }?.value
    }

    public func vmInfo() async throws -> VMInfo {
        try await get("/api/vm/info")
    }

    /// Switch the device into H.264 mode. The server's `vm/screen` endpoint takes
    /// `type` ("type" | "fps" | "quality" | "resolution" | "gop") and `value`. To
    /// select the codec, send `type:"type"` with `value:1` (h264) or `value:0` (mjpeg).
    public func selectH264() async throws {
        try await postNoData("/api/vm/screen", ScreenReq(type: "type", value: 1))
    }

    /// Set the H.264 encoder's bitrate. The device reads a `quality` above 100 as kbps and
    /// applies it live by restarting its encoder (one keyframe, the socket stays open). It
    /// clamps to 500...10000; the web UI offers 1000, 2000, 3000 and 5000.
    public func setH264Bitrate(kbps: Int) async throws {
        try await postNoData("/api/vm/screen", ScreenReq(type: "quality", value: kbps))
    }

    /// Type a string into the remote machine via the HID paste endpoint.
    /// Limit: server enforces ~1024 chars; ~30ms per keystroke.
    public func paste(_ content: String, language: String = "en") async throws {
        try await postNoData("/api/hid/paste", PasteReq(content: content, langue: language))
    }

    // MARK: - Firmware

    /// Asks the device to check Sipeed's update server for the latest application version.
    public func firmwareVersions() async throws -> KVMFirmwareVersions {
        struct Rsp: Decodable { let current: String; let latest: String }
        let rsp: Rsp = try await get("/api/application/version")
        let newer = rsp.latest.compare(rsp.current, options: .numeric) == .orderedDescending
        return KVMFirmwareVersions(current: rsp.current, latest: rsp.latest, updateAvailable: newer)
    }

    /// The device downloads, verifies (SHA-512) and installs the latest application before it
    /// answers, then restarts its service a second later.
    public func installFirmwareUpdate() async throws {
        let _: Empty = try await send(
            method: "POST", path: "/api/application/update", body: nil, authenticated: true,
            timeout: Self.firmwareInstallTimeout
        )
    }

    private static let firmwareInstallTimeout: TimeInterval = 15 * 60

    // MARK: - HTTP plumbing

    private struct Envelope<T: Decodable>: Decodable {
        let code: Int
        let msg: String
        let data: T?
    }

    private struct Empty: Decodable {}
    private struct ScreenReq: Encodable { let type: String; let value: Int }
    private struct PasteReq: Encodable { let content: String; let langue: String }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await send(method: "GET", path: path, body: nil, authenticated: true)
    }

    private func post<Body: Encodable, T: Decodable>(_ path: String, _ body: Body, authenticated: Bool = true) async throws -> T {
        let data = try JSONEncoder().encode(body)
        return try await send(method: "POST", path: path, body: data, authenticated: authenticated)
    }

    private func postNoData<Body: Encodable>(_ path: String, _ body: Body) async throws {
        let _: Empty = try await post(path, body)
    }

    private func send<T: Decodable>(
        method: String, path: String, body: Data?, authenticated: Bool, timeout: TimeInterval = 60
    ) async throws -> T {
        let (data, _): (T?, HTTPURLResponse) = try await exchange(
            method: method, path: path, body: body, authenticated: authenticated, timeout: timeout
        )
        if let data { return data }
        // Endpoints that return no data (`OkRsp`) — synthesize an empty value of T.
        if let empty = Empty() as? T { return empty }
        throw NanoKVMError.decodingFailed("envelope has no `data` for required type \(T.self)")
    }

    /// One request, checked for HTTP and envelope errors; `data` is nil when the device sent none.
    private func exchange<T: Decodable>(
        method: String, path: String, body: Data?, authenticated: Bool, timeout: TimeInterval
    ) async throws -> (T?, HTTPURLResponse) {
        guard
            let baseURL = device.baseURL,
            let url = URL(string: path, relativeTo: baseURL)
        else { throw NanoKVMError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        if authenticated {
            guard let token else { throw NanoKVMError.missingToken }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("nano-kvm-token=\(token)", forHTTPHeaderField: "Cookie")
        }

        let (responseData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NanoKVMError.unexpectedStatus(-1) }
        guard (200..<300).contains(http.statusCode) else { throw NanoKVMError.unexpectedStatus(http.statusCode) }

        let envelope: Envelope<T>
        do {
            envelope = try JSONDecoder().decode(Envelope<T>.self, from: responseData)
        } catch {
            throw NanoKVMError.decodingFailed(String(describing: error))
        }
        if envelope.code != 0 {
            throw NanoKVMError.serverError(code: envelope.code, message: envelope.msg)
        }
        return (envelope.data, http)
    }
}

// MARK: - Response models

public struct VMInfo: Decodable, Sendable, Equatable {
    public struct IP: Decodable, Sendable, Equatable {
        public let name: String
        public let addr: String
        public let version: String
        public let type: String
    }
    public let ips: [IP]
    public let mdns: String
    public let image: String?
    public let application: String?
    public let deviceKey: String?
}

// MARK: - URLSession seam for tests

public protocol URLSessionProtocol: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: URLSessionProtocol {}
