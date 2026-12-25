@testable import KVMCore
import XCTest

/// Vectors computed outside this code (Python's SHA-1, OpenSSL's AES) from the record format
/// in zDesk's measured description of Apple's RFB 3.889.
final class RFBAppleRecordLayerTests: XCTestCase {
    private let keys = RFBAppleRecordKeys(key: Data(0..<16), iv: Data(16..<32))
    /// "hello" then "ab": two records, the second chained from the first and counted as 1.
    private let twoRecords = Data(hex: "0020c2c84a51efbfeb9a84e3b9e83dd11c2686fb5d7dca66028cf06c37df3995924900201ee6045eee69c41913d05cb826eb78568ed1c5c8869b29ac1e3afbb82fcafd54")

    func test_sealChainsRecordsAndCountsThem() throws {
        let sealer = try RFBAppleRecordSealer(keys: keys)
        let wire = try sealer.seal(Data("hello".utf8)) + sealer.seal(Data("ab".utf8))
        XCTAssertEqual(wire, twoRecords)
    }

    func test_openReadsChainedRecords() throws {
        let opener = try RFBAppleRecordOpener(keys: keys)
        XCTAssertEqual(try opener.open(twoRecords.subdata(in: 2..<34)), Data("hello".utf8))
        XCTAssertEqual(try opener.open(twoRecords.subdata(in: 36..<68)), Data("ab".utf8))
    }

    func test_openRefusesARecordThatFailsItsIntegrityCheck() throws {
        let opener = try RFBAppleRecordOpener(keys: keys)
        var record = twoRecords.subdata(in: 2..<34)
        record[record.startIndex + 3] ^= 0x01
        XCTAssertThrowsError(try opener.open(record))
    }

    func test_aMessageLargerThanOneRecordSpansSeveral() throws {
        let message = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
        let wire = try RFBAppleRecordSealer(keys: keys).seal(message)
        let opener = try RFBAppleRecordOpener(keys: keys)

        var bodies = Data()
        var offset = wire.startIndex
        var records = 0
        while offset < wire.endIndex {
            let length = Int(wire[offset]) << 8 | Int(wire[offset + 1])
            bodies += try opener.open(wire.subdata(in: offset + 2..<offset + 2 + length))
            offset += 2 + length
            records += 1
        }
        XCTAssertEqual(bodies, message)
        XCTAssertEqual(records, 3)
    }

    func test_unwrapRekeyRecoversTheKeyAndIV() throws {
        let body = Data(hex: "00000001db7ce67af13de57a95d922e5325abf13771098a6b78cb45c029cf1c0ddee0f1b")
        XCTAssertEqual(try RFBAppleRecordLayer.unwrapRekey(body, wrapKey: Data(32..<48)), keys)
    }

    func test_setEncryptionMessagesAreAppleViewersBytes() {
        XCTAssertEqual(RFBClientMessage.appleSetEncryptionStart, Data(hex: "120000010001000100000001"))
        XCTAssertEqual(RFBClientMessage.appleDecryptInbound, Data(hex: "1200000200010000"))
    }
}

private extension Data {
    init(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
