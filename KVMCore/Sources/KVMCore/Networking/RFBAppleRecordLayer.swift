import CommonCrypto
import CryptoKit
import Foundation

/// Apple's RFB 3.889 record layer: once the Mac hands over a key, every message in both
/// directions travels as records.
///
///     wire       u16 ciphertext length, then the ciphertext
///     plaintext  u16 body length, body, zero filler to a block, 20-byte SHA-1
///     SHA-1      over u32 sequence number (big-endian), then the plaintext before it
///
/// One AES-128-CBC chain per direction for the whole session (a record's last block is the
/// next one's IV) and a sequence number per direction that never resets. A message may span
/// records; the reader joins bodies as a byte stream. As measured in zDesk's
/// `docs/apple-vnc-889.md`, "The record layer".
public struct RFBAppleRecordKeys: Equatable, Sendable {
    public let key: Data
    public let iv: Data
}

enum RFBAppleRecordLayer {
    static let blockSize = kCCBlockSizeAES128
    static let trailerSize = Insecure.SHA1.byteCount
    /// The most ciphertext a u16 length can name, in whole blocks.
    static let maxCiphertext = (Int(UInt16.max) / blockSize) * blockSize
    static let maxBody = maxCiphertext - 2 - trailerSize
    /// u32 generation, then the key and the IV, each one AES block wrapped under the wrap key.
    static let rekeyLength = 4 + 2 * blockSize
    /// The rectangle encoding that carries the rekey.
    static let rekeyEncoding: Int32 = 0x44f

    /// The wrap key is MD5 of the DH shared secret, the key that encrypted the credentials.
    /// Each half is a single AES-ECB block, unrelated to the CBC that follows.
    static func unwrapRekey(_ body: Data, wrapKey: Data) throws -> RFBAppleRecordKeys {
        guard body.count == rekeyLength else {
            throw RFBError.malformedMessage("rekey of \(body.count) bytes, not \(rekeyLength)")
        }
        let start = body.startIndex + 4
        let cipher = try RFBAESCipher(operation: kCCDecrypt, key: wrapKey, iv: nil)
        let key = try cipher.process(body.subdata(in: start..<start + blockSize))
        let iv = try cipher.process(body.subdata(in: start + blockSize..<start + 2 * blockSize))
        return RFBAppleRecordKeys(key: key, iv: iv)
    }

    static func integrity(sequence: UInt32, _ plaintext: Data) -> Data {
        var hash = Insecure.SHA1()
        withUnsafeBytes(of: sequence.bigEndian) { hash.update(bufferPointer: $0) }
        hash.update(data: plaintext)
        return Data(hash.finalize())
    }
}

/// Frames outgoing messages. Not thread-safe: the caller serialises sealing with sending,
/// since the chain and the count must follow the order bytes reach the wire.
final class RFBAppleRecordSealer {
    private let cipher: RFBAESCipher
    private var sequence: UInt32 = 0

    init(keys: RFBAppleRecordKeys) throws {
        cipher = try RFBAESCipher(operation: kCCEncrypt, key: keys.key, iv: keys.iv)
    }

    func seal(_ message: Data) throws -> Data {
        var wire = Data()
        var offset = message.startIndex
        repeat {
            let end = min(message.endIndex, offset + RFBAppleRecordLayer.maxBody)
            wire += try sealRecord(message[offset..<end])
            offset = end
        } while offset < message.endIndex
        return wire
    }

    private func sealRecord(_ body: Data) throws -> Data {
        let unpadded = 2 + body.count + RFBAppleRecordLayer.trailerSize
        let filler = (RFBAppleRecordLayer.blockSize - unpadded % RFBAppleRecordLayer.blockSize) % RFBAppleRecordLayer.blockSize
        var plaintext = Data()
        plaintext.reserveCapacity(unpadded + filler)
        plaintext.append(UInt8(body.count >> 8))
        plaintext.append(UInt8(body.count & 0xff))
        plaintext += body
        plaintext += Data(count: filler)
        plaintext += RFBAppleRecordLayer.integrity(sequence: sequence, plaintext)
        sequence &+= 1

        let ciphertext = try cipher.process(plaintext)
        var record = Data([UInt8(ciphertext.count >> 8), UInt8(ciphertext.count & 0xff)])
        record += ciphertext
        return record
    }
}

/// Opens incoming records, one at a time, checking each before its body is handed on.
final class RFBAppleRecordOpener {
    private let cipher: RFBAESCipher
    private var sequence: UInt32 = 0

    init(keys: RFBAppleRecordKeys) throws {
        cipher = try RFBAESCipher(operation: kCCDecrypt, key: keys.key, iv: keys.iv)
    }

    /// `ciphertext` is one record, without its u16 length.
    func open(_ ciphertext: Data) throws -> Data {
        let trailer = RFBAppleRecordLayer.trailerSize
        guard ciphertext.count >= 2 + trailer + 2, ciphertext.count % RFBAppleRecordLayer.blockSize == 0 else {
            throw RFBError.malformedMessage("record of \(ciphertext.count) bytes")
        }
        let plaintext = try cipher.process(ciphertext)
        let checked = plaintext.prefix(plaintext.count - trailer)
        guard RFBAppleRecordLayer.integrity(sequence: sequence, checked) == plaintext.suffix(trailer) else {
            throw RFBError.malformedMessage("record \(sequence) failed its integrity check")
        }
        sequence &+= 1
        let bodyLength = Int(plaintext[plaintext.startIndex]) << 8 | Int(plaintext[plaintext.startIndex + 1])
        guard 2 + bodyLength <= checked.count else {
            throw RFBError.malformedMessage("record body of \(bodyLength) bytes overruns its record")
        }
        return plaintext.subdata(in: plaintext.startIndex + 2..<plaintext.startIndex + 2 + bodyLength)
    }
}

/// A CommonCrypto AES cryptor without padding: CBC when given an IV, ECB without one. The
/// record layer's keys are AES-128; SRTP's are AES-256.
/// A CBC cryptor keeps its chain across `process` calls, which is the record layer's chain.
final class RFBAESCipher {
    private let cryptor: CCCryptorRef

    init(operation: Int, key: Data, iv: Data?) throws {
        guard [kCCKeySizeAES128, kCCKeySizeAES256].contains(key.count),
              iv.map({ $0.count == kCCBlockSizeAES128 }) ?? true else {
            throw RFBError.malformedMessage("AES key or IV of the wrong size")
        }
        var ref: CCCryptorRef?
        let options = CCOptions(iv == nil ? kCCOptionECBMode : 0)
        let status = key.withUnsafeBytes { keyBytes in
            (iv ?? Data()).withUnsafeBytes { ivBytes in
                CCCryptorCreate(
                    CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), options,
                    keyBytes.baseAddress, key.count,
                    iv == nil ? nil : ivBytes.baseAddress, &ref
                )
            }
        }
        guard status == kCCSuccess, let ref else {
            throw RFBError.malformedMessage("AES cryptor failed to start (\(status))")
        }
        cryptor = ref
    }

    deinit { CCCryptorRelease(cryptor) }

    /// `data` must be whole blocks.
    func process(_ data: Data) throws -> Data {
        var output = Data(count: data.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                CCCryptorUpdate(cryptor, input.baseAddress, data.count, out.baseAddress, data.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == data.count else {
            throw RFBError.malformedMessage("AES failed (\(status))")
        }
        return output
    }
}
