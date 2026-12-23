import XCTest
@testable import KVMCore

final class NanoKVMFirmwareUpdateTests: XCTestCase {
    private func makeClient(_ session: MockURLSession) async -> NanoKVMClient {
        let client = NanoKVMClient(device: Device(name: "test", host: "nanokvm.local"), session: session)
        await client.setToken("t")
        return client
    }

    func test_firmwareVersions_readsCurrentAndLatest() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"code":0,"msg":"success","data":{"current":"2.2.9","latest":"2.2.10"}}"#))
        let client = await makeClient(session)

        let versions = try await client.firmwareVersions()

        XCTAssertEqual(session.sent[0].httpMethod, "GET")
        XCTAssertEqual(session.sent[0].url?.absoluteString, "http://nanokvm.local/api/application/version")
        XCTAssertEqual(versions, KVMFirmwareVersions(current: "2.2.9", latest: "2.2.10", updateAvailable: true))
    }

    func test_firmwareVersions_aNewerInstalledBuildIsNotAnUpdate() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"code":0,"msg":"success","data":{"current":"2.3.0","latest":"2.2.10"}}"#))
        let client = await makeClient(session)

        let versions = try await client.firmwareVersions()

        XCTAssertFalse(versions.updateAvailable)
    }

    func test_installFirmwareUpdate_postsUpdateWithALongTimeout() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"code":0,"msg":"success","data":null}"#))
        let client = await makeClient(session)

        try await client.installFirmwareUpdate()

        let request = session.sent[0]
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://nanokvm.local/api/application/update")
        XCTAssertGreaterThanOrEqual(request.timeoutInterval, 600, "the device downloads and installs before it answers")
    }

    func test_installFirmwareUpdate_surfacesTheDevicesFailure() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"code":-1,"msg":"update failed: no space","data":null}"#))
        let client = await makeClient(session)

        do {
            try await client.installFirmwareUpdate()
            XCTFail("expected error")
        } catch NanoKVMError.serverError(_, let message) {
            XCTAssertEqual(message, "update failed: no space")
        }
    }
}

final class GLKVMFirmwareUpdateTests: XCTestCase {
    private func makeClient(_ session: MockURLSession) async -> GLKVMClient {
        let device = Device(name: "Comet", host: "kvm.local", scheme: .https, kvmType: .comet)
        let client = GLKVMClient(device: device, session: session, firmwarePollInterval: .zero)
        await client.setAuthToken("token")
        return client
    }

    func test_firmwareVersions_readsCompareResult() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"""
        {"ok":true,"result":{"local_model":"rm1","local_version":"V1.4.0 release1",
         "server_model":"rm1","server_version":"V1.5.0 release1","error":null}}
        """#))
        let client = await makeClient(session)

        let versions = try await client.firmwareVersions()

        XCTAssertEqual(session.sent[0].url?.absoluteString, "https://kvm.local/api/upgrade/compare")
        XCTAssertEqual(session.sent[0].value(forHTTPHeaderField: "Cookie"), "auth_token=token")
        XCTAssertEqual(versions, KVMFirmwareVersions(current: "V1.4.0 release1", latest: "V1.5.0 release1", updateAvailable: true))
    }

    func test_firmwareVersions_sameVersionIsNotAnUpdate() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"ok":true,"result":{"local_version":"V1.5.0 release1","server_version":"V1.5.0 release1","error":null}}"#))
        let client = await makeClient(session)

        let versions = try await client.firmwareVersions()

        XCTAssertFalse(versions.updateAvailable)
    }

    func test_firmwareVersions_throwsTheReportedError() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"ok":true,"result":{"local_version":"V1.4.0","server_version":"","error":"Release channel returned status code: 503"}}"#))
        let client = await makeClient(session)

        do {
            _ = try await client.firmwareVersions()
            XCTFail("expected error")
        } catch GLKVMError.firmware(let message) {
            XCTAssertEqual(message, "Release channel returned status code: 503")
        }
    }

    func test_installFirmwareUpdate_downloadsWaitsForTheImageThenStartsVerifiedUpgrade() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"ok":true,"result":{"size":300}}"#))
        session.enqueue(.init(json: #"{"ok":true,"result":{"size":100,"total_size":300}}"#))
        session.enqueue(.init(json: #"{"ok":true,"result":{"size":300,"total_size":300}}"#))
        session.enqueue(.init(json: #"{"ok":true,"result":{"status":"Upgrade started","stdout":"","stderr":""}}"#))
        let client = await makeClient(session)

        try await client.installFirmwareUpdate()

        XCTAssertEqual(session.sent.map { "\($0.httpMethod ?? "") \($0.url?.absoluteString ?? "")" }, [
            "GET https://kvm.local/api/upgrade/download",
            "GET https://kvm.local/api/upgrade/download_info",
            "GET https://kvm.local/api/upgrade/download_info",
            "POST https://kvm.local/api/upgrade/start",
        ])
        XCTAssertFalse(session.sent[3].url?.query?.contains("skip_verify") ?? false, "never skip the signature check")
    }

    func test_installFirmwareUpdate_throwsWhenTheDeviceRejectsTheImage() async throws {
        let session = MockURLSession()
        session.enqueue(.init(json: #"{"ok":true,"result":{"size":300}}"#))
        session.enqueue(.init(json: #"{"ok":true,"result":{"size":300,"total_size":300}}"#))
        session.enqueue(.init(json: #"""
        {"ok":true,"result":{"status":"Upgrade failed","signature_valid":false,"firmware_valid":true,
         "message":"Firmware signature verification failed"}}
        """#))
        let client = await makeClient(session)

        do {
            try await client.installFirmwareUpdate()
            XCTFail("expected error")
        } catch GLKVMError.firmware(let message) {
            XCTAssertEqual(message, "Firmware signature verification failed")
        }
    }

    func test_installFirmwareUpdate_throwsWhenTheDownloadCannotStart() async throws {
        let session = MockURLSession()
        session.enqueue(.init(status: 400, json: #"{"ok":false,"result":{"error":"BadRequestError","error_msg":"Unable to get firmware filename"}}"#))
        let client = await makeClient(session)

        do {
            try await client.installFirmwareUpdate()
            XCTFail("expected error")
        } catch GLKVMError.firmware(let message) {
            XCTAssertEqual(message, "Unable to get firmware filename")
        }
    }
}
