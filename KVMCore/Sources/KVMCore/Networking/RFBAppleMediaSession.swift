import Darwin
@preconcurrency import CoreMedia
import Foundation
import Network

/// The High Performance stream's logic, apart from its sockets: authentic picture packets
/// in, whole pictures out, and the reports the Mac needs back. Not thread-safe: one queue.
final class RFBAppleMediaSession {
    enum Leg: Equatable { case audio, video }

    private static let reportInterval: Duration = .seconds(1)
    /// The Mac drops a keyframe request under a second after its last keyframe, so ask again.
    private static let keyframeRequestInterval: Duration = .milliseconds(500)

    private let offers: RFBAppleMediaOffers
    private let pictures: RFBAppleSRTPReceiver
    private let sound: RFBAppleSRTPReceiver
    private let audioReports: RFBAppleSRTCPSender
    private let videoReports: RFBAppleSRTCPSender
    /// The Mac reports on each leg every second, pictures or not.
    private static let silenceLimit: Duration = .seconds(10)

    private var depacketizer = RFBAppleHEVCDepacketizer()
    private var feedback: RFBAppleRateFeedback
    private var macSSRC: UInt32?
    /// The offer's size, which a refresh request names.
    private var size: (width: UInt16, height: UInt16) = (0, 0)
    private var lastHeard: ContinuousClock.Instant?
    private var offeredAt: ContinuousClock.Instant?
    private var lastPacket: ContinuousClock.Instant?
    private var lastPicture: ContinuousClock.Instant?
    /// When the one-way delay rose above `highDelay`, while it stays there.
    private var delayHighSince: ContinuousClock.Instant?
    /// Packets this recent mean the screen is moving.
    private static let liveLimit: Duration = .seconds(1)
    /// Longer than a keyframe takes to come, asked for every half second.
    private static let noPictureLimit: Duration = .seconds(4)
    /// A queue this deep for this long is one the Mac's 20 Mbit/s floor can't drain.
    private static let highDelay = 0.5
    private static let delayLimit: Duration = .seconds(3)
    private var lastReports: ContinuousClock.Instant?
    private var lastKeyframeRequest: ContinuousClock.Instant?
    private(set) var picturePackets = 0
    private(set) var picturesOut = 0
    private(set) var refreshesAsked = 0
    private(set) var keyframesAsked = 0

    init(offers: RFBAppleMediaOffers, epoch: ContinuousClock.Instant) throws {
        self.offers = offers
        pictures = try RFBAppleSRTPReceiver(masterKey: offers.videoKeys.serverToViewer)
        sound = try RFBAppleSRTPReceiver(masterKey: offers.audioKeys.serverToViewer)
        audioReports = try RFBAppleSRTCPSender(masterKey: offers.audioKeys.viewerToServer)
        videoReports = try RFBAppleSRTCPSender(masterKey: offers.videoKeys.viewerToServer)
        feedback = RFBAppleRateFeedback(epoch: epoch)
    }

    var wantsKeyframe: Bool { depacketizer.needsKeyframe }

    /// An offer went out: its stream owes a packet from now.
    func offered(width: Int, height: Int, at now: ContinuousClock.Instant = .now) {
        size = (UInt16(clamping: width), UInt16(clamping: height))
        lastHeard = now
        offeredAt = now
    }

    /// Whether the picture's leg has heard nothing since the offer for too long.
    func isSilent(at now: ContinuousClock.Instant) -> Bool {
        lastHeard.map { now - $0 >= Self.silenceLimit } ?? false
    }

    /// A datagram on the picture's leg, which is connected to the Mac's port, so anything on
    /// it is the Mac's. Its own reports are SRTCP and pass by.
    func received(video datagram: Data, at now: ContinuousClock.Instant) -> RFBAppleHEVCDepacketizer.Picture? {
        lastHeard = now
        guard let rtp = pictures.unprotect(datagram), rtp.payloadType == 100 else { return nil }
        picturePackets += 1
        macSSRC = rtp.ssrc
        feedback.received(ssrc: rtp.ssrc, timestamp: rtp.timestamp, at: now)
        lastPacket = now
        if feedback.delay > Self.highDelay {
            delayHighSince = delayHighSince ?? now
        } else {
            delayHighSince = nil
        }
        guard let picture = depacketizer.push(rtp) else { return nil }
        picturesOut += 1
        lastPicture = now
        return picture
    }

    /// Why the link can't carry the stream, or nil. Judged only while packets arrive: a
    /// still screen sends none, which says nothing about the link.
    func overwhelmed(at now: ContinuousClock.Instant) -> String? {
        guard let lastPacket, now - lastPacket < Self.liveLimit else { return nil }
        // An offer restarts the Mac's stream, so it restarts the wait too.
        if let since = [lastPicture, offeredAt].compactMap({ $0 }).max(), now - since >= Self.noPictureLimit {
            return "no picture got through for \(Int((now - since).seconds)) seconds"
        }
        if let delayHighSince, now - delayHighSince >= Self.delayLimit {
            return "pictures arrived over \(Int(feedback.delay * 1000)) ms late"
        }
        return nil
    }

    /// A datagram on the sound's leg: an AAC-ELD unit (payload type 101), one a packet.
    /// The Mac's own reports on the leg pass by.
    func received(audio datagram: Data) -> Data? {
        guard let rtp = sound.unprotect(datagram), rtp.payloadType == 101 else { return nil }
        return rtp.payload
    }

    /// The decoder has `picture`: the Mac may predict a refresh from it.
    func acknowledgement(of picture: RFBAppleHEVCDepacketizer.Picture) -> Data {
        videoReports.protect(RFBAppleRTCP.acknowledgement(from: offers.videoSSRC, picture: picture.timestamp))
    }

    /// A picture the decoder refused leaves nothing to predict from but a keyframe.
    func pictureFailed() {
        depacketizer.resync()
    }

    /// What to send now; called every 50 ms, as Apple's viewer sends its rate reports.
    func due(at now: ContinuousClock.Instant) -> [(leg: Leg, datagram: Data)] {
        var out: [(leg: Leg, datagram: Data)] = []
        if lastReports.map({ now - $0 >= Self.reportInterval }) ?? true {
            lastReports = now
            out.append((.audio, audioReports.protect(RFBAppleRTCP.receiverReport(from: offers.audioSSRC))))
            out.append((.video, videoReports.protect(RFBAppleRTCP.receiverReport(from: offers.videoSSRC))))
        }
        if let report = feedback.report(from: offers.videoSSRC, at: now) {
            out.append((.video, videoReports.protect(report)))
        }
        if wantsKeyframe, let macSSRC,
           lastKeyframeRequest.map({ now - $0 >= Self.keyframeRequestInterval }) ?? true {
            lastKeyframeRequest = now
            let request: Data
            if depacketizer.resumesAtRefresh && size.width > 0 {
                refreshesAsked += 1
                request = RFBAppleRTCP.refreshRequest(from: offers.videoSSRC, about: macSSRC, width: size.width, height: size.height)
            } else {
                keyframesAsked += 1
                request = RFBAppleRTCP.pictureLossIndication(from: offers.videoSSRC, about: macSSRC)
            }
            out.append((.video, videoReports.protect(request)))
        }
        return out
    }
}

/// The two UDP legs and the decoder around an `RFBAppleMediaSession`. The Mac sends from
/// each port it named to the same port here, so each leg binds that port (shared, in case
/// this Mac serves Screen Sharing too) and connects to the Mac's.
final class RFBAppleMediaReceiver: @unchecked Sendable {
    let ports: (audio: UInt16, video: UInt16)
    private let queue = DispatchQueue(label: "com.kvmconsole.rfb.media", qos: .userInteractive)
    private let session: RFBAppleMediaSession
    private let decoder: RFBAppleHEVCDecoder
    private var audio: RFBUDPLeg?
    private var video: RFBUDPLeg?
    private var timer: DispatchSourceTimer?
    private var lastLog = ContinuousClock.now
    private let onSilence: @Sendable () -> Void
    private var silenceReported = false
    private let onOverwhelmed: @Sendable (String) -> Void
    private var overwhelmReported = false
    private let soundDecoder: RFBAppleSoundDecoder?
    private let soundPlayer: RFBAppleSoundPlayer

    /// `onSilence` runs once if the picture's leg hears nothing for a while after an offer,
    /// and `onOverwhelmed` once, with why, if the link can't carry the stream.
    init(
        offers: RFBAppleMediaOffers,
        mac: NWEndpoint.Host,
        ports: (audio: UInt16, video: UInt16),
        output: @escaping @Sendable (CMSampleBuffer) -> Void,
        onSilence: @escaping @Sendable () -> Void,
        onOverwhelmed: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        self.ports = ports
        self.onSilence = onSilence
        self.onOverwhelmed = onOverwhelmed
        session = try RFBAppleMediaSession(offers: offers, epoch: .now)
        decoder = RFBAppleHEVCDecoder(output: output)
        do {
            soundDecoder = try RFBAppleSoundDecoder()
        } catch {
            KVMLog.rfb.error("RFB High Performance sound has no decoder; the picture goes on without it")
            soundDecoder = nil
        }
        soundPlayer = RFBAppleSoundPlayer(queue: queue)
        audio = try RFBUDPLeg(mac: mac, port: ports.audio, queue: queue) { [weak self] datagram in
            self?.receivedAudio(datagram)
        }
        video = try RFBUDPLeg(mac: mac, port: ports.video, queue: queue) { [weak self] datagram in
            self?.receivedVideo(datagram)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func offered(width: Int, height: Int) {
        queue.async { [self] in session.offered(width: width, height: height) }
    }

    /// Silences the sound, which keeps arriving.
    func setSoundMuted(_ muted: Bool) {
        queue.async { [self] in soundPlayer.muted = muted }
    }

    func close() {
        queue.sync {
            soundPlayer.stop()
            timer?.cancel()
            timer = nil
            audio?.close()
            video?.close()
            audio = nil
            video = nil
            decoder.invalidate()
        }
    }

    private func receivedAudio(_ datagram: Data) {
        guard let unit = session.received(audio: datagram), let sound = soundDecoder?.decode(unit) else { return }
        soundPlayer.play(sound)
    }

    private func receivedVideo(_ datagram: Data) {
        guard let picture = session.received(video: datagram, at: .now) else { return }
        if decoder.decode(picture.nalUnits) {
            video?.send(session.acknowledgement(of: picture))
        } else {
            KVMLog.rfb.error("RFB High Performance picture did not decode; asking for a keyframe")
            session.pictureFailed()
        }
    }

    private func tick() {
        let now = ContinuousClock.now
        for (leg, datagram) in session.due(at: now) {
            (leg == .audio ? audio : video)?.send(datagram)
        }
        if !silenceReported, session.isSilent(at: now) {
            silenceReported = true
            onSilence()
        }
        if !overwhelmReported, let reason = session.overwhelmed(at: now) {
            overwhelmReported = true
            onOverwhelmed(reason)
        }
        if now - lastLog >= .seconds(10) {
            lastLog = now
            KVMLog.rfb.info("RFB High Performance: \(self.session.picturePackets, privacy: .public) packets, \(self.session.picturesOut, privacy: .public) pictures, \(self.session.refreshesAsked, privacy: .public) refreshes and \(self.session.keyframesAsked, privacy: .public) keyframes asked")
        }
    }
}

/// A UDP socket bound to `port` here and connected to `port` on the Mac. POSIX, because
/// Network.framework doesn't share a bound port (`SO_REUSEPORT`).
final class RFBUDPLeg {
    private let fd: Int32
    private let source: DispatchSourceRead

    init(mac: NWEndpoint.Host, port: UInt16, queue: DispatchQueue, onDatagram: @escaping (Data) -> Void) throws {
        guard var remote = Self.address(mac, port: port) else {
            throw RFBError.mediaStreamUnreachable("the Mac's address was not resolved")
        }
        var local = sockaddr_storage()
        local.ss_len = remote.ss_len
        local.ss_family = remote.ss_family
        withUnsafeMutableBytes(of: &local) { $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
        let length = socklen_t(remote.ss_len)

        let family = Int32(remote.ss_family)
        fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw RFBError.mediaStreamUnreachable("no UDP socket (\(String(cString: strerror(errno))))") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        // A keyframe arrives as one burst at the link's speed; a small buffer loses its tail.
        var buffer: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        let fd = fd
        func check(_ result: Int32, _ step: String) throws {
            guard result == 0 else {
                let reason = String(cString: strerror(errno))
                Darwin.close(fd)
                throw RFBError.mediaStreamUnreachable("UDP port \(port) could not \(step) (\(reason))")
            }
        }
        try check(withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) } }, "be bound")
        try check(withUnsafePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }, "reach the Mac")
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = recv(fd, &bytes, bytes.count, 0)
                guard count > 0 else { break }
                onDatagram(Data(bytes[0..<count]))
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    /// A numeric address: `sockaddr_in` or `sockaddr_in6`, whose port both sit at offset 2.
    private static func address(_ host: NWEndpoint.Host, port: UInt16) -> sockaddr_storage? {
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { raw in
            switch host {
            case .ipv4(let address):
                var value = sockaddr_in()
                value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                value.sin_family = sa_family_t(AF_INET)
                value.sin_port = port.bigEndian
                withUnsafeMutableBytes(of: &value.sin_addr) { $0.copyBytes(from: address.rawValue) }
                raw.storeBytes(of: value, as: sockaddr_in.self)
            case .ipv6(let address):
                var value = sockaddr_in6()
                value.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                value.sin6_family = sa_family_t(AF_INET6)
                value.sin6_port = port.bigEndian
                value.sin6_scope_id = address.interface.map { UInt32($0.index) } ?? 0
                withUnsafeMutableBytes(of: &value.sin6_addr) { $0.copyBytes(from: address.rawValue) }
                raw.storeBytes(of: value, as: sockaddr_in6.self)
            default:
                break
            }
        }
        return storage.ss_family == 0 ? nil : storage
    }

    func send(_ datagram: Data) {
        _ = datagram.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    func close() {
        source.cancel()
    }
}
