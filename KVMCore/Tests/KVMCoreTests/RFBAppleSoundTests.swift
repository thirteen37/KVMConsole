import AVFoundation
import XCTest
@testable import KVMCore

final class RFBAppleSoundTests: XCTestCase {
    /// AAC-ELD as the Mac's is: 48 kHz stereo, 480-sample frames, from Apple's own encoder.
    private func encodedTone(frames: Int) throws -> [Data] {
        let pcm = RFBAppleSoundDecoder.outputFormat
        var eld = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
        )
        let compressed = try XCTUnwrap(AVAudioFormat(streamDescription: &eld))
        let encoder = try XCTUnwrap(AVAudioConverter(from: pcm, to: compressed))
        var sample = 0
        var units: [Data] = []
        while units.count < frames {
            let out = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: encoder.maximumOutputPacketSize)
            var error: NSError?
            _ = encoder.convert(to: out, error: &error) { count, status in
                let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: count)!
                input.frameLength = count
                for frame in 0..<Int(count) {
                    let value = Float(sin(Double(sample + frame) * 2 * .pi * 440 / 48_000)) * 0.5
                    input.floatChannelData![0][frame] = value
                    input.floatChannelData![1][frame] = value
                }
                sample += Int(count)
                status.pointee = .haveData
                return input
            }
            XCTAssertNil(error)
            if out.packetCount == 1 {
                units.append(Data(bytes: out.data, count: Int(out.byteLength)))
            }
        }
        return units
    }

    /// The Mac never sends its stream's configuration, so the decoder is told it: these
    /// are the units Apple's encoder makes for that configuration, and they decode to sound.
    func test_decodesTheMacsAACELD() throws {
        let decoder = try RFBAppleSoundDecoder()
        var decoded = 0
        var peak: Float = 0
        for unit in try encodedTone(frames: 20) {
            guard let buffer = decoder.decode(unit) else { continue }
            XCTAssertEqual(buffer.format, RFBAppleSoundDecoder.outputFormat)
            decoded += Int(buffer.frameLength)
            for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(buffer.floatChannelData![0][frame])) }
        }
        XCTAssertGreaterThanOrEqual(decoded, 15 * 480)
        XCTAssertGreaterThan(peak, 0.3)
    }

    func test_aDamagedUnitDecodesToNothing() throws {
        XCTAssertNil(try RFBAppleSoundDecoder().decode(Data()))
    }

    /// 60 ms buffered before playing, to ride out uneven arrival.
    func test_playingStartsOnceSixtyMillisecondsAreQueued() {
        var backlog = RFBAppleSoundBacklog()
        for _ in 0..<5 { XCTAssertEqual(backlog.arrive(), .queue(startPlaying: false)) }
        XCTAssertEqual(backlog.arrive(), .queue(startPlaying: true))
        XCTAssertEqual(backlog.arrive(), .queue(startPlaying: false))
    }

    /// Past 150 ms queued, sound is dropped so it never lags far behind the picture.
    func test_soundPast150MillisecondsBehindIsDropped() {
        var backlog = RFBAppleSoundBacklog()
        for _ in 0..<15 { _ = backlog.arrive() }
        XCTAssertEqual(backlog.arrive(), .drop)
        XCTAssertFalse(backlog.played())
        XCTAssertEqual(backlog.arrive(), .queue(startPlaying: false))
    }

    /// Run dry, playing pauses until the 60 ms are back, rather than playing each unit as
    /// it comes with nothing in hand for the next late one.
    func test_runningDryRefillsBeforePlayingAgain() {
        var backlog = RFBAppleSoundBacklog()
        for _ in 0..<6 { _ = backlog.arrive() }
        for _ in 0..<5 { XCTAssertFalse(backlog.played()) }
        XCTAssertTrue(backlog.played(), "dry: pause")
        for _ in 0..<5 { XCTAssertEqual(backlog.arrive(), .queue(startPlaying: false)) }
        XCTAssertEqual(backlog.arrive(), .queue(startPlaying: true))
    }
}
