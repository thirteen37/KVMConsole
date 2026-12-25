@preconcurrency import CoreMedia
@preconcurrency import VideoToolbox
import Foundation

/// Decodes the Mac's High Performance pictures (HEVC Range Extensions, 4:4:4) into BGRA
/// sample buffers for the display. Not thread-safe: the media receiver calls it from its
/// own queue.
final class RFBAppleHEVCDecoder {
    private let output: @Sendable (CMSampleBuffer) -> Void
    private var parameterSets: [Data] = []
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    init(output: @escaping @Sendable (CMSampleBuffer) -> Void) {
        self.output = output
    }

    deinit { invalidate() }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    /// False when the picture can't be decoded, and the stream needs a keyframe.
    func decode(_ nalUnits: [Data]) -> Bool {
        // VPS, SPS and PPS are 32, 33 and 34; a keyframe carries all three.
        let sets = nalUnits.filter { (32...34).contains(($0[0] >> 1) & 0x3f) }
        if sets.count == 3, sets != parameterSets {
            invalidate()
            parameterSets = sets
        }
        if session == nil {
            guard parameterSets.count == 3, createSession() else { return false }
        }
        guard let session, let format else { return false }

        var sample = Data()
        for unit in nalUnits where !(32...34).contains((unit[0] >> 1) & 0x3f) {
            sample += withUnsafeBytes(of: UInt32(unit.count).bigEndian) { Data($0) }
            sample += unit
        }
        guard !sample.isEmpty, let buffer = Self.sampleBuffer(sample, format: format) else { return sample.isEmpty }

        let output = output
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) {
            status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer, let decoded = Self.displayBuffer(imageBuffer) else { return }
            output(decoded)
        }
        return status == noErr
    }

    private func createSession() -> Bool {
        var newFormat: CMVideoFormatDescription?
        let pointers = parameterSets.map { set in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: copy, count: set.count)
            return UnsafePointer(copy)
        }
        defer { pointers.forEach { $0.deallocate() } }
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: pointers,
            parameterSetSizes: parameterSets.map(\.count),
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &newFormat
        )
        guard status == noErr, let newFormat else {
            KVMLog.rfb.error("RFB HEVC parameter sets refused: \(status, privacy: .public)")
            return false
        }
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        var newSession: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: nil,
            imageBufferAttributes: attributes,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard sessionStatus == noErr, let newSession else {
            KVMLog.rfb.error("RFB HEVC decoder not created: \(sessionStatus, privacy: .public)")
            return false
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let size = CMVideoFormatDescriptionGetDimensions(newFormat)
        KVMLog.rfb.info("RFB HEVC decoder: \(size.width, privacy: .public)x\(size.height, privacy: .public)")
        format = newFormat
        session = newSession
        return true
    }

    private static func sampleBuffer(_ data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: 0, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == noErr else { return nil }
        var buffer: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer
        ) == noErr else { return nil }
        return buffer
    }

    /// The decoded picture, stamped now and marked to show at once, as RFB frames are.
    private static func displayBuffer(_ image: CVImageBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &buffer
        ) == noErr, let buffer,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0
        else { return nil }
        let attachment = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            attachment,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
        return buffer
    }
}
