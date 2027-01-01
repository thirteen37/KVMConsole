import CoreGraphics
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation

@MainActor
public final class RFBSession: KVMSession {
    public var onStateChange: ((KVMSessionState) -> Void)?
    public var onVideoSize: ((CGSize?) -> Void)?
    public var onFlush: (() -> Void)?
    public var onHostStatusChange: ((KVMHostStatus?) -> Void)?
    /// The remote pointer's shape, where the server sends one (Apple Screen Sharing).
    public var onRemoteCursor: ((RemoteCursor) -> Void)?

    public private(set) var state: KVMSessionState = .disconnected {
        didSet {
            onStateChange?(state)
        }
    }

    /// The device's mode; `profile` is what the connection runs, which Automatic's
    /// fallback swaps for Standard.
    private var baseProfile: RFBSessionProfile
    private var profile: RFBSessionProfile
    /// Shared by every viewer, so a fallback holds across windows and reconnects.
    private static var automaticModeMemory = RFBAutomaticModeMemory()
    private let passwordStore: PasswordStore
    private let renderCoordinator: SampleBufferRenderCoordinator
    private var client: RFBClient?
    private var mouseMoveCoalescer: MouseMoveCoalescer?
    private var streamTask: Task<Void, Never>?
    /// After Automatic gave way: back to High Performance once the fallback is forgotten.
    private var retryTask: Task<Void, Never>?
    private var generation: Int = 0
    /// The viewer's window, which High Performance sizes the Mac's virtual display to.
    private var windowSize: (size: CGSize, scale: CGFloat, enlargement: CGFloat)?
    private var windowSizeTask: Task<Void, Never>?
    private var soundMuted = false
    /// A live resize reports every step; the Mac gets the size it settles at.
    private static let windowSizeSettleDelay: Duration = .milliseconds(300)

    public init(
        profile: RFBSessionProfile,
        passwordStore: PasswordStore = KeychainPasswordStore(),
        renderCoordinator: SampleBufferRenderCoordinator = SampleBufferRenderCoordinator()
    ) {
        self.baseProfile = profile
        self.profile = profile
        self.passwordStore = passwordStore
        self.renderCoordinator = renderCoordinator
    }

    public var isStreaming: Bool {
        streamTask != nil
    }

    public var powerControl: KVMPowerControl? { nil }

    public var hostStatus: KVMHostStatus? { nil }

    public func connect(_ configuration: KVMSessionConfiguration) {
        disconnect(updateState: false)
        start(configuration)
    }

    private func start(_ configuration: KVMSessionConfiguration) {
        generation &+= 1
        let myGeneration = generation
        state = .connecting
        profile = baseProfile.starting(
            fellBackRecently: Self.automaticModeMemory.fellBackRecently(configuration.device.id)
        )

        let client = RFBClient(
            device: configuration.device,
            profile: profile,
            onSampleBuffer: { [renderCoordinator] sampleBuffer in
                renderCoordinator.enqueue(sampleBuffer)
            },
            onVideoSize: { [weak self] videoSize in
                Task { @MainActor in
                    guard let self, self.generation == myGeneration else { return }
                    self.onVideoSize?(videoSize)
                    if self.state == .connecting {
                        self.state = .streaming
                    }
                }
            },
            onAuthenticated: { [passwordStore] in
                try? passwordStore.savePassword(configuration.password, for: configuration.passwordAccount)
            },
            onRoundTrip: { [stats = renderCoordinator.stats] roundTrip in
                stats.recordRoundTrip(roundTrip)
            },
            onCursor: { [weak self] cursor in
                Task { @MainActor in
                    guard let self, self.generation == myGeneration else { return }
                    self.onRemoteCursor?(cursor)
                }
            }
        )
        let mouseMoveCoalescer = MouseMoveCoalescer { report in
            await client.sendMouseReport(report)
        }
        self.client = client
        self.mouseMoveCoalescer = mouseMoveCoalescer
        if let windowSize {
            Task {
                await client.setWindowSize(
                    windowSize.size, scale: windowSize.scale, enlargement: windowSize.enlargement
                )
            }
        }
        if soundMuted {
            Task { await client.setSoundMuted(true) }
        }

        streamTask = Task { [weak self] in
            do {
                try await client.connectAndRun(password: configuration.password)
                await MainActor.run {
                    guard let self, self.generation == myGeneration else { return }
                    self.finishDisconnected()
                }
            } catch {
                let isCancellation = error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                await MainActor.run {
                    guard let self, self.generation == myGeneration else { return }
                    if isCancellation {
                        self.clearResources(cancelTask: false)
                    } else if error as? RFBError == .stalled {
                        self.reconnectAfterStall(configuration)
                    } else if case .highPerformanceFallback(let reason)? = error as? RFBError {
                        self.fallBackToStandard(configuration, because: reason)
                    } else {
                        self.finishWithError(error)
                    }
                }
            }
        }
    }

    public func disconnect(updateState: Bool = true) {
        generation &+= 1
        retryTask?.cancel()
        retryTask = nil
        clearResources(cancelTask: true)
        if updateState {
            state = .disconnected
        }
        onFlush?()
    }

    public func sendKeyboardReport(_ report: HIDKeyboardReport) {
        guard let client else { return }
        client.sendKeyboardReport(report)
    }

    public func sendMouseReport(_ report: HIDMouseAbsoluteReport) {
        guard let mouseMoveCoalescer else { return }
        Task(priority: .userInitiated) {
            await mouseMoveCoalescer.enqueue(report)
        }
    }

    /// Whether this session can bring sound: High Performance's, chosen or Automatic's.
    public var carriesSound: Bool { baseProfile.usesAppleHighPerformance }

    /// The Apple mode the connection runs, which Automatic settles for itself.
    public var runningAppleMode: Device.AppleScreenSharingMode {
        profile.usesAppleHighPerformance ? .highPerformance : .standard
    }

    /// Takes effect on the next `connect`.
    public func setAppleMode(_ mode: Device.AppleScreenSharingMode) {
        baseProfile = .apple(mode)
    }

    public func setSoundMuted(_ muted: Bool) {
        soundMuted = muted
        guard let client else { return }
        Task { await client.setSoundMuted(muted) }
    }

    public func setWindowSize(_ size: CGSize, scale: CGFloat, enlargement: CGFloat = 1) {
        // Kept in Standard too: the viewer can switch to High Performance without a resize.
        windowSize = (size, scale, enlargement)
        windowSizeTask?.cancel()
        guard baseProfile.usesAppleHighPerformance else { return }
        windowSizeTask = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.windowSizeSettleDelay)) != nil,
                  let client = self?.client else { return }
            await client.setWindowSize(size, scale: scale, enlargement: enlargement)
        }
    }

    /// Keeps the last frame (no `onFlush`) so the viewer can dim it while we reconnect.
    private func reconnectAfterStall(_ configuration: KVMSessionConfiguration) {
        KVMLog.rfb.info("RFB server stalled; reconnecting")
        clearResources(cancelTask: false)
        start(configuration)
    }

    /// Automatic gave way: Standard from now, and for a while on this device's next
    /// connections, in any window.
    private func fallBackToStandard(_ configuration: KVMSessionConfiguration, because reason: String) {
        KVMLog.rfb.info("RFB Automatic: High Performance gave way to Standard: \(reason, privacy: .public)")
        Self.automaticModeMemory.fellBack(configuration.device.id)
        clearResources(cancelTask: false)
        start(configuration)
        // Standard costs far more CPU, so it lasts only until the fallback is forgotten.
        guard let retryAt = Self.automaticModeMemory.retryAt(configuration.device.id) else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            guard (try? await Task.sleep(until: retryAt)) != nil,
                  let self, self.streamTask != nil, self.profile != self.baseProfile,
                  !Self.automaticModeMemory.fellBackRecently(configuration.device.id) else { return }
            KVMLog.rfb.info("RFB Automatic: trying High Performance again")
            self.clearResources(cancelTask: true)
            self.start(configuration)
        }
    }

    private func finishDisconnected() {
        clearResources(cancelTask: false)
        state = .disconnected
        onFlush?()
    }

    private func finishWithError(_ error: Error) {
        KVMLog.rfb.error("RFB session failed: \(error.localizedDescription, privacy: .public)")
        clearResources(cancelTask: false)
        state = .error(error.localizedDescription)
        onFlush?()
    }

    private func clearResources(cancelTask: Bool) {
        if cancelTask {
            streamTask?.cancel()
        }
        streamTask = nil

        let client = client
        self.client = nil
        let mouseMoveCoalescer = mouseMoveCoalescer
        self.mouseMoveCoalescer = nil
        Task {
            await mouseMoveCoalescer?.cancel()
            await client?.close()
        }
    }
}
