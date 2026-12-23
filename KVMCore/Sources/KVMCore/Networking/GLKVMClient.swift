import Foundation

public enum GLKVMError: Error, LocalizedError, Equatable {
    case invalidURL
    case unexpectedStatus(Int)
    case missingAuthToken
    case firmware(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid GLKVM URL."
        case .unexpectedStatus(let code): return "GLKVM returned HTTP \(code)."
        case .missingAuthToken: return "GLKVM did not return an auth cookie."
        case .firmware(let message): return message
        }
    }
}

public actor GLKVMClient: KVMPowerControl, KVMFirmwareUpdater {
    private enum ATXPowerAction: String, Sendable {
        case on
        case off
        case forceOff = "off_hard"
        case reset = "reset_hard"
    }

    private enum ATXClickButton: String, Sendable {
        case powerLong = "power_long"
    }

    public let device: Device
    private let session: URLSessionProtocol
    private let ownedSession: URLSession?
    private let firmwarePollInterval: Duration
    public private(set) var authToken: String?

    public init(device: Device, session: URLSessionProtocol? = nil, firmwarePollInterval: Duration = .seconds(1)) {
        self.device = device
        self.firmwarePollInterval = firmwarePollInterval
        if let session {
            self.session = session
            self.ownedSession = nil
        } else if device.allowsInsecureTLS {
            let delegate = InsecureTLSDelegate()
            let owned = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            self.session = owned
            self.ownedSession = owned
        } else {
            self.session = URLSession.shared
            self.ownedSession = nil
        }
    }

    public func setAuthToken(_ token: String?) {
        authToken = token
    }

    public func close() {
        ownedSession?.invalidateAndCancel()
    }

    public func login(password: String) async throws {
        guard let url = url(path: "/api/auth/login") else { throw GLKVMError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formEncoded([
            "user": device.username,
            "passwd": password,
        ])

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GLKVMError.unexpectedStatus(-1) }
        guard (200..<300).contains(http.statusCode) else { throw GLKVMError.unexpectedStatus(http.statusCode) }
        guard let token = Self.authToken(from: http) else { throw GLKVMError.missingAuthToken }
        authToken = token
    }

    private func atxPower(_ action: ATXPowerAction) async throws {
        try await postNoBody(path: "/api/atx/power", queryItems: [
            URLQueryItem(name: "action", value: action.rawValue),
        ])
    }

    private func atxClick(_ button: ATXClickButton) async throws {
        try await postNoBody(path: "/api/atx/click", queryItems: [
            URLQueryItem(name: "button", value: button.rawValue),
        ])
    }

    public func setStreamerVideoFormatH264() async throws {
        try await postNoBody(path: "/api/streamer/set_params", queryItems: [
            URLQueryItem(name: "video_format", value: "0"),
            URLQueryItem(name: "h264_gop", value: "30"),
        ])
    }

    public func powerOn() async throws { try await atxPower(.on) }
    public func powerOff() async throws { try await atxPower(.off) }
    public func forceOff() async throws { try await atxPower(.forceOff) }
    public func reset() async throws { try await atxPower(.reset) }
    public func longPressPower() async throws { try await atxClick(.powerLong) }

    // MARK: - Firmware

    /// Asks the device to compare its firmware with GL.iNet's release channel. Like GL.iNet's
    /// own UI, any difference counts as an update: the two sides aren't formatted for ordering.
    public func firmwareVersions() async throws -> KVMFirmwareVersions {
        struct Compare: Decodable {
            let local_version: String
            let server_version: String
            let error: String?
        }
        let compare: Compare = try await firmwareRequest("GET", "/api/upgrade/compare")
        if let error = compare.error { throw GLKVMError.firmware(error) }
        return KVMFirmwareVersions(
            current: compare.local_version,
            latest: compare.server_version,
            updateAvailable: !compare.server_version.isEmpty && compare.server_version != compare.local_version
        )
    }

    /// Has the device download the release image, waits until it is all there, then starts the
    /// flash. The device checks the image's signature first and reboots once flashing starts.
    public func installFirmwareUpdate() async throws {
        struct Progress: Decodable { let size: Int; let total_size: Int? }
        struct Start: Decodable { let status: String; let message: String?; let stderr: String? }

        let _: Progress = try await firmwareRequest("GET", "/api/upgrade/download")
        var lastSize = -1
        var lastProgress = ContinuousClock.now
        while true {
            let progress: Progress = try await firmwareRequest("GET", "/api/upgrade/download_info")
            let total = progress.total_size ?? 0
            if total > 0, progress.size >= total { break }
            if progress.size != lastSize {
                lastSize = progress.size
                lastProgress = .now
            } else if ContinuousClock.now - lastProgress > Self.firmwareDownloadStallLimit {
                throw GLKVMError.firmware("The firmware download stalled.")
            }
            try await Task.sleep(for: firmwarePollInterval)
        }

        // No skip_verify, and save_config stays at its default of keeping the settings.
        let start: Start = try await firmwareRequest("POST", "/api/upgrade/start")
        guard start.status == "Upgrade started" else {
            let reason = [start.message, start.stderr].compactMap { $0 }.first { !$0.isEmpty }
            throw GLKVMError.firmware(reason ?? start.status)
        }
    }

    private struct KVMDReply<R: Decodable>: Decodable { let ok: Bool; let result: R? }
    private struct KVMDFailure: Decodable { let error_msg: String? }

    private static let firmwareDownloadStallLimit: Duration = .seconds(120)

    /// kvmd wraps replies in `{ok, result}`; a failure's reason is in `result.error_msg`.
    private func firmwareRequest<T: Decodable>(_ method: String, _ path: String) async throws -> T {
        guard let url = url(path: path) else { throw GLKVMError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        addAuth(to: &request)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GLKVMError.unexpectedStatus(-1) }
        if !(200..<300).contains(http.statusCode) {
            let failure = try? JSONDecoder().decode(KVMDReply<KVMDFailure>.self, from: data)
            if let message = failure?.result?.error_msg { throw GLKVMError.firmware(message) }
            throw GLKVMError.unexpectedStatus(http.statusCode)
        }
        guard let result = try JSONDecoder().decode(KVMDReply<T>.self, from: data).result else {
            throw GLKVMError.firmware("GLKVM sent an empty reply to \(path).")
        }
        return result
    }

    private func postNoBody(path: String, queryItems: [URLQueryItem]) async throws {
        guard let url = url(path: path, queryItems: queryItems) else { throw GLKVMError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        addAuth(to: &request)

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GLKVMError.unexpectedStatus(-1) }
        guard (200..<300).contains(http.statusCode) else { throw GLKVMError.unexpectedStatus(http.statusCode) }
    }

    private func addAuth(to request: inout URLRequest) {
        guard let authToken else { return }
        request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
    }

    private func url(path: String, queryItems: [URLQueryItem] = []) -> URL? {
        guard let baseURL = device.baseURL else { return nil }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        return components?.url
    }

    private func formEncoded(_ fields: [String: String]) -> Data {
        let body = fields
            .sorted { $0.key < $1.key }
            .map { key, value in
                "\(percentEncode(key))=\(percentEncode(value))"
            }
            .joined(separator: "&")
        return Data(body.utf8)
    }

    private func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func authToken(from response: HTTPURLResponse) -> String? {
        let header = response.allHeaderFields.first { key, _ in
            (key as? String)?.caseInsensitiveCompare("Set-Cookie") == .orderedSame
        }?.value as? String
        guard let header else { return nil }
        return header
            .split(separator: ";", omittingEmptySubsequences: true)
            .lazy
            .compactMap { part -> String? in
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "auth_token" else {
                    return nil
                }
                return String(pair[1])
            }
            .first
    }
}
