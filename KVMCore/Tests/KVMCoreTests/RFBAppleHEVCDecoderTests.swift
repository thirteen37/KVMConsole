@preconcurrency import CoreMedia
@preconcurrency import VideoToolbox
import XCTest
@testable import KVMCore

final class RFBAppleHEVCDecoderTests: XCTestCase {
    /// A keyframe VideoToolbox encodes comes out of the decoder as a BGRA picture its size.
    func test_decodesAKeyframeIntoAPictureForTheDisplay() throws {
        let units = try encodeOneHEVCKeyframe(width: 320, height: 192)
        let decoded = expectation(description: "a picture")
        let size = LockedBox<CGSize?>(nil)
        let decoder = RFBAppleHEVCDecoder { buffer in
            let image = CMSampleBufferGetImageBuffer(buffer)!
            size.value = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_32BGRA)
            decoded.fulfill()
        }
        XCTAssertTrue(decoder.decode(units))
        wait(for: [decoded], timeout: 5)
        XCTAssertEqual(size.value, CGSize(width: 320, height: 192))
    }

    func test_aPictureBeforeAnyParameterSetsAsksForAKeyframe() {
        let decoder = RFBAppleHEVCDecoder { _ in XCTFail("nothing to decode") }
        XCTAssertFalse(decoder.decode([Data([0x02, 0x01, 0x77])]))
    }

    /// VPS, SPS, PPS and the picture's units, as the depacketizer hands them on.
    private func encodeOneHEVCKeyframe(width: Int, height: Int) throws -> [Data] {
        var created: VTCompressionSession?
        XCTAssertEqual(VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created
        ), noErr)
        let session = try XCTUnwrap(created)
        defer { VTCompressionSessionInvalidate(session) }

        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
        let encoded = LockedBox<CMSampleBuffer?>(nil)
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: try XCTUnwrap(pixels), presentationTimeStamp: .zero, duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil
        ) { _, _, buffer in encoded.value = buffer }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let sample = try XCTUnwrap(encoded.value)

        var units: [Data] = []
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            units.append(Data(bytes: try XCTUnwrap(pointer), count: size))
        }
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        var at = 0
        while at + 4 <= bytes.count {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            units.append(bytes.subdata(in: at + 4..<at + 4 + length))
            at += 4 + length
        }
        return units
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
