import XCTest
@testable import KVMCore

final class DeviceCodableTests: XCTestCase {
    func test_decodesLegacyJsonWithoutLastConnectedAt() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Lab",
          "host": "nanokvm.local",
          "port": 80,
          "scheme": "http",
          "username": "admin"
        }
        """

        let device = try JSONDecoder().decode(Device.self, from: Data(json.utf8))

        XCTAssertNil(device.lastConnectedAt)
        XCTAssertNil(device.nanoKVMBitrateKbps, "older entries stay adaptive")
        XCTAssertEqual(device.kvmType, .nanoKVMLite)
        XCTAssertEqual(device.name, "Lab")
        XCTAssertEqual(device.host, "nanokvm.local")
    }

    func test_fixedBitrateRoundTrips() throws {
        let device = Device(name: "Lab", host: "nanokvm.local", nanoKVMBitrateKbps: 1000)
        let decoded = try JSONDecoder().decode(Device.self, from: JSONEncoder().encode(device))
        XCTAssertEqual(decoded.nanoKVMBitrateKbps, 1000)
    }

    func test_decodesKvmTypeWhenPresent() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Lab",
          "host": "nanokvm.local",
          "port": 80,
          "scheme": "http",
          "username": "admin",
          "kvmType": "comet"
        }
        """

        let device = try JSONDecoder().decode(Device.self, from: Data(json.utf8))

        XCTAssertEqual(device.kvmType, .comet)
    }

    func test_remapsLegacyIPNanoKVMUSBToLite() throws {
        // On origin/main `.nanoKVMUSB` was the IP-based default. A legacy device stored
        // with that type plus a host (and no USB device fields) must remap to
        // `.nanoKVMLite` so it still routes to NanoKVMSession.
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Lab",
          "host": "nanokvm.local",
          "port": 80,
          "scheme": "http",
          "username": "admin",
          "kvmType": "nanoKVMUSB"
        }
        """

        let device = try JSONDecoder().decode(Device.self, from: Data(json.utf8))

        XCTAssertEqual(device.kvmType, .nanoKVMLite)
        XCTAssertNil(device.videoDeviceUniqueID)
        XCTAssertNil(device.serialDevicePath)
    }

    func test_keepsUSBDeviceWithoutHostAsUSB() throws {
        // A genuine USB capture-stick device has an empty host and USB fields set, so it
        // must NOT be remapped to `.nanoKVMLite`.
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Bench USB",
          "host": "",
          "port": 0,
          "scheme": "http",
          "username": "",
          "kvmType": "nanoKVMUSB",
          "videoDeviceUniqueID": "0xfd11ce10",
          "serialDevicePath": "/dev/cu.usbserial-1140"
        }
        """

        let device = try JSONDecoder().decode(Device.self, from: Data(json.utf8))

        XCTAssertEqual(device.kvmType, .nanoKVMUSB)
        XCTAssertEqual(device.videoDeviceUniqueID, "0xfd11ce10")
        XCTAssertEqual(device.serialDevicePath, "/dev/cu.usbserial-1140")
    }

    func test_roundTripsUSBFields() throws {
        let original = Device(
            name: "Bench USB",
            host: "",
            port: 0,
            scheme: .http,
            username: "",
            kvmType: .nanoKVMUSB,
            videoDeviceUniqueID: "0xfd11ce10",
            serialDevicePath: "/dev/cu.usbserial-A50285BI"
        )

        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(Device.self, from: data)

        XCTAssertEqual(restored.videoDeviceUniqueID, "0xfd11ce10")
        XCTAssertEqual(restored.serialDevicePath, "/dev/cu.usbserial-A50285BI")
        XCTAssertEqual(restored.kvmType, .nanoKVMUSB)
    }

    func test_decodesLegacyAppleRFBAsAppleScreenSharing() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Mac",
          "host": "mac.local",
          "port": 5900,
          "scheme": "http",
          "username": "yuxi",
          "kvmType": "appleRFB"
        }
        """

        let device = try JSONDecoder().decode(Device.self, from: Data(json.utf8))

        XCTAssertEqual(device.kvmType, .appleScreenSharing)
    }

    /// The old High Performance toggle: on stays High Performance; off, or an entry from
    /// before it, becomes Automatic, since off was only the default.
    func test_appleScreenSharingModeComesFromTheOldToggle() throws {
        func decoded(_ extra: String) throws -> Device {
            let json = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Mac","host":"mac","port":5900,"scheme":"http","username":"me","kvmType":"appleScreenSharing"\#(extra)}"#
            return try JSONDecoder().decode(Device.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decoded(#","appleHighPerformance":true"#).appleScreenSharingMode, .highPerformance)
        XCTAssertEqual(try decoded(#","appleHighPerformance":false"#).appleScreenSharingMode, .automatic)
        XCTAssertEqual(try decoded("").appleScreenSharingMode, .automatic)
        XCTAssertEqual(try decoded(#","appleScreenSharingMode":"standard","appleHighPerformance":true"#).appleScreenSharingMode, .standard)
    }

    func test_appleScreenSharingModeRoundTrips() throws {
        let device = Device(name: "Mac", host: "mac", kvmType: .appleScreenSharing, appleScreenSharingMode: .standard)
        let decoded = try JSONDecoder().decode(Device.self, from: JSONEncoder().encode(device))
        XCTAssertEqual(decoded.appleScreenSharingMode, .standard)
    }

}
