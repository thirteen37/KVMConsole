@preconcurrency import AVFoundation
import Foundation

/// High Performance's sound: the Mac's AAC-ELD units, one an RTP packet, decoded and played.
///
/// What the stream is comes from zDesk's measurement (`src/aac_eld.rs`): AAC-ELD at 48 kHz,
/// stereo, 480-sample (10 ms) frames, no SBR. The Mac never sends that configuration, so the
/// decoder is told it.
final class RFBAppleSoundDecoder {
    /// What the decoder makes and the player plays: 48 kHz stereo float.
    static let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    /// The configuration as an MPEG-4 elementary-stream descriptor, the cookie Apple's
    /// converter takes, as its own AAC-ELD encoder writes it for this stream. Its
    /// AudioSpecificConfig is `f8 e6 50 00`: object type 39, 48 kHz, stereo, 480 samples.
    private static let cookie = Data([
        0x03, 0x80, 0x80, 0x80, 0x24, 0x00, 0x00, 0x00, 0x04, 0x80, 0x80, 0x80, 0x16, 0x40, 0x14,
        0x00, 0x18, 0x00, 0x00, 0x01, 0xf4, 0x00, 0x00, 0x01, 0xf4, 0x00, 0x05, 0x80, 0x80, 0x80,
        0x04, 0xf8, 0xe6, 0x50, 0x00, 0x06, 0x80, 0x80, 0x80, 0x01, 0x02,
    ])

    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init() throws {
        var eld = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
        )
        guard let inputFormat = AVAudioFormat(streamDescription: &eld),
              let converter = AVAudioConverter(from: inputFormat, to: Self.outputFormat) else {
            throw RFBError.malformedMessage("no AAC-ELD decoder")
        }
        converter.magicCookie = Self.cookie
        self.inputFormat = inputFormat
        self.converter = converter
    }

    /// One unit's 10 ms, or nil for a unit that doesn't decode.
    func decode(_ unit: Data) -> AVAudioPCMBuffer? {
        guard !unit.isEmpty,
              let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: 480) else { return nil }
        let input = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: unit.count)
        unit.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: unit.count)
        input.byteLength = UInt32(unit.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(unit.count)
        )
        var given = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if given {
                inputStatus.pointee = .noDataNow
                return nil
            }
            given = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

/// How much sound is queued to play, in 10 ms units, and what to do with the next.
struct RFBAppleSoundBacklog: Equatable {
    /// Queued before playing starts: enough to ride out uneven arrival.
    static let startDepth = 6
    /// Queued past this, a unit is dropped, so the sound never lags far behind the picture.
    static let maxDepth = 15

    enum Arrival: Equatable {
        case drop
        case queue(startPlaying: Bool)
    }

    private(set) var queued = 0
    private(set) var playing = false

    mutating func arrive() -> Arrival {
        guard queued < Self.maxDepth else { return .drop }
        queued += 1
        guard !playing, queued >= Self.startDepth else { return .queue(startPlaying: false) }
        playing = true
        return .queue(startPlaying: true)
    }

    /// A unit has played. True when that leaves nothing queued: pause, and refill first.
    mutating func played() -> Bool {
        queued = max(0, queued - 1)
        guard queued == 0, playing else { return false }
        playing = false
        return true
    }
}

/// Plays decoded sound as it arrives, on `queue`, the media stream's.
final class RFBAppleSoundPlayer: @unchecked Sendable {
    private let queue: DispatchQueue
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var backlog = RFBAppleSoundBacklog()
    /// Bumped when the engine restarts, so its old buffers' completions are ignored.
    private var generation = 0

    init(queue: DispatchQueue) {
        self.queue = queue
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: RFBAppleSoundDecoder.outputFormat)
        #if os(iOS)
        // Alongside other apps' sound rather than in place of it.
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    /// Silences this viewer's sound; it still arrives and is decoded.
    var muted = false {
        didSet { engine.mainMixerNode.outputVolume = muted ? 0 : 1 }
    }

    /// On `queue`.
    func play(_ buffer: AVAudioPCMBuffer) {
        if !engine.isRunning {
            // First sound, or the output device changed, which stops the engine.
            node.stop()
            backlog = RFBAppleSoundBacklog()
            generation += 1
            do {
                try engine.start()
            } catch {
                KVMLog.rfb.error("RFB High Performance sound did not start: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        guard case .queue(let startPlaying) = backlog.arrive() else { return }
        let generation = generation
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.generation == generation, self.backlog.played() else { return }
                self.node.pause()
            }
        }
        if startPlaying {
            node.play()
        }
    }

    func stop() {
        generation += 1
        node.stop()
        engine.stop()
    }
}
