import Combine
import Foundation

public enum FullscreenKeyCaptureMode: Equatable, Sendable {
    case allKeys
    case limited
    case off
}

@MainActor
public final class ViewerViewModel: ObservableObject {
    @Published public var device: Device
    @Published public var state: KVMSessionState = .disconnected
    @Published public var errorMessage: String?
    @Published public var videoSize: CGSize?
    // The toggles are remembered per device.
    @Published public var isKeyboardCaptureEnabled: Bool {
        didSet { viewerState.isKeyboardCaptureEnabled = isKeyboardCaptureEnabled }
    }
    @Published public var isMouseCaptureEnabled: Bool {
        didSet { viewerState.isMouseCaptureEnabled = isMouseCaptureEnabled }
    }
    @Published public var isScrollInverted: Bool {
        didSet { viewerState.isScrollInverted = isScrollInverted }
    }
    /// The dot to aim with: the host cursor in H.264 video lags a full round trip behind the mouse.
    @Published public var showsLocalCursor: Bool {
        didSet { viewerState.showsLocalCursor = showsLocalCursor }
    }
    @Published public var passwordPrompt: String?
    @Published public var passwordInput: String = ""
    @Published public var isFullscreen: Bool = false
    @Published public var showFullscreenBanner: Bool = false
    @Published public var fullscreenKeyCaptureMode: FullscreenKeyCaptureMode = .off
    @Published public var hostStatus: KVMHostStatus?
    /// This window's sound, where the session brings any (High Performance).
    @Published public var isSoundMuted: Bool {
        didSet {
            viewerState.isSoundMuted = isSoundMuted
            (session as? RFBSession)?.setSoundMuted(isSoundMuted)
        }
    }
    /// The remote pointer's shape, where the server sends one; nil until it does.
    @Published public private(set) var remoteCursor: RemoteCursor?
    /// Frame rate, bitrate and latency for the toolbar, refreshed each second; `nil` unless streaming.
    @Published public private(set) var streamStats: StreamStatsMeter.Snapshot?

    public var toggleFullscreen: (() -> Void)?
    public let renderCoordinator: SampleBufferRenderCoordinator
    public let zoom = ViewerZoomState()

    /// What High Performance's picture starts zoomed to. Its display is at least 800×600
    /// points, about twice an iPhone's width, so unzoomed everything is half size there.
    private let highPerformanceZoom: CGFloat
    private let session: any KVMSession
    private let passwordStore: PasswordStore
    private let viewerStates: ViewerStateStore
    private var viewerState: ViewerState {
        didSet {
            if viewerState != oldValue { viewerStates.save(viewerState, for: device.id) }
        }
    }
    private let onConnected: ((Device.ID) -> Void)?
    private let onAppleModeChange: ((Device.ID, Device.AppleScreenSharingMode) -> Void)?
    private var bannerTask: Task<Void, Never>?
    /// App Nap throttles an unwatched app's sockets and timers until its streams freeze.
    private var appNapActivity: NSObjectProtocol?
    var holdsOffAppNap: Bool { appNapActivity != nil }
    private var zoomObservers: Set<AnyCancellable> = []

    public init(
        device: Device,
        passwordStore: PasswordStore = KeychainPasswordStore(),
        viewerStates: ViewerStateStore = ViewerStateStore(),
        session injectedSession: (any KVMSession)? = nil,
        highPerformanceZoom: CGFloat = DeviceIdiom.isPhone ? 2 : 1,
        onConnected: ((Device.ID) -> Void)? = nil,
        onAppleModeChange: ((Device.ID, Device.AppleScreenSharingMode) -> Void)? = nil
    ) {
        let renderCoordinator = SampleBufferRenderCoordinator()
        let viewerState = viewerStates.state(for: device.id)
        _device = Published(initialValue: device)
        self.passwordStore = passwordStore
        self.viewerStates = viewerStates
        self.highPerformanceZoom = highPerformanceZoom
        self.viewerState = viewerState
        _isKeyboardCaptureEnabled = Published(initialValue: viewerState.isKeyboardCaptureEnabled ?? true)
        _isMouseCaptureEnabled = Published(initialValue: viewerState.isMouseCaptureEnabled ?? true)
        _isScrollInverted = Published(initialValue: viewerState.isScrollInverted ?? true)
        _showsLocalCursor = Published(initialValue: viewerState.showsLocalCursor ?? true)
        _isSoundMuted = Published(initialValue: viewerState.isSoundMuted ?? false)
        self.onConnected = onConnected
        self.onAppleModeChange = onAppleModeChange
        self.renderCoordinator = renderCoordinator
        self.session = injectedSession ?? KVMSessionFactory.make(
            for: device,
            passwordStore: passwordStore,
            renderCoordinator: renderCoordinator
        )
        (session as? RFBSession)?.setSoundMuted(isSoundMuted)
        session.onStateChange = { [weak self] state in
            guard let self else { return }
            self.state = state
            self.errorMessage = state.errorMessage
            self.holdOffAppNap(state == .connecting || state == .streaming)
            if state == .streaming {
                self.onConnected?(self.device.id)
            }
        }
        session.onVideoSize = { [weak self] videoSize in
            guard let self else { return }
            if self.videoSize != videoSize {
                self.videoSize = videoSize
                self.zoom.videoSize = videoSize
            }
            // Automatic can change mode without a flush, so this follows the one running.
            let mode = (self.session as? RFBSession)?.runningAppleMode
            self.zoom.start(at: mode == .highPerformance ? self.highPerformanceZoom : 1)
        }
        session.onFlush = { [weak self] in
            self?.flushVideo()
        }
        session.onHostStatusChange = { [weak self] status in
            self?.hostStatus = status
        }
        (session as? RFBSession)?.onRemoteCursor = { [weak self] cursor in
            if self?.remoteCursor != cursor { self?.remoteCursor = cursor }
        }

        // Forward only scale/center changes — the body uses those to drive VideoRenderView. Other
        // zoom @Published fields (notably the per-mouse-event cursorNormalized) would re-render the
        // viewer and re-run updateUIView/updateNSView on every cursor move; MinimapView observes
        // the zoom directly via @ObservedObject and handles those updates on its own.
        zoom.$scale.dropFirst().map { _ in () }
            .merge(with: zoom.$center.dropFirst().map { _ in () })
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &zoomObservers)

        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let snapshot = self.renderCoordinator.stats.takeSnapshot()
                let stats = self.state == .streaming ? snapshot : nil
                if self.streamStats != stats { self.streamStats = stats }
            }
        }

        attemptAutoConnect()
    }

    /// Lets the Mac sleep when idle: App Nap is all this holds off.
    private func holdOffAppNap(_ hold: Bool) {
        if hold, appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Streaming \(device.name)"
            )
        } else if !hold, let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
    }

    public var isStreaming: Bool { session.isStreaming }
    /// Reconnecting while the last frame is still on screen: an automatic reconnect keeps the
    /// video size, whereas a fresh connect flushes it.
    public var isReconnecting: Bool { state == .connecting && videoSize != nil }
    public var powerControl: KVMPowerControl? { session.powerControl }
    public var supportsPowerControl: Bool { device.kvmType == .comet }
    public var supportsHostStatus: Bool { device.kvmType == .comet }

    public var supportsAppleModes: Bool { device.kvmType == .appleScreenSharing }

    /// The mode to show: the one running while streaming, so Automatic says which it settled
    /// on, and the device's choice otherwise.
    public var displayedAppleMode: Device.AppleScreenSharingMode {
        guard state == .streaming, let session = session as? RFBSession else {
            return device.appleScreenSharingMode
        }
        return session.runningAppleMode
    }

    /// The device's mode, saved with it. A live session, or one that failed, reconnects in
    /// the new mode; a disconnected one stays so.
    public var appleMode: Device.AppleScreenSharingMode {
        get { device.appleScreenSharingMode }
        set {
            guard newValue != device.appleScreenSharingMode else { return }
            (session as? RFBSession)?.setAppleMode(newValue)
            device.appleScreenSharingMode = newValue
            onAppleModeChange?(device.id, newValue)
            if isStreaming || state.errorMessage != nil { reconnect() }
        }
    }

    public func reconnect() {
        guard device.kvmType.requiresPasswordAuthentication else {
            passwordPrompt = nil
            connect(with: "")
            return
        }
        if let savedPassword = savedPassword(), !savedPassword.isEmpty {
            passwordPrompt = nil
            connect(with: savedPassword)
        } else {
            passwordPrompt = ""
            passwordInput = ""
        }
    }

    public func submitPassword() {
        let password = passwordInput
        guard !password.isEmpty else { return }
        passwordPrompt = nil
        connect(with: password)
    }

    public func disconnect() {
        session.disconnect(updateState: true)
    }

    /// The macOS window's frame, as `NSWindow.frameDescriptor` gives it.
    public var windowFrame: String? {
        get { viewerState.windowFrame }
        set { viewerState.windowFrame = newValue }
    }

    /// Whether the viewer was last left in full screen, unlike `isFullscreen`, which is now.
    public var reopensInFullscreen: Bool {
        get { viewerState.isFullscreen ?? false }
        set { viewerState.isFullscreen = newValue }
    }

    public func handleTripleEscape() {
        // Leaving full screen isn't a choice to have input off the next time.
        let remembered = viewerState
        isKeyboardCaptureEnabled = false
        isMouseCaptureEnabled = false
        viewerState = remembered
        toggleFullscreen?()
    }

    public func presentFullscreenBanner() {
        bannerTask?.cancel()
        showFullscreenBanner = true
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.showFullscreenBanner = false
            }
        }
    }

    public func clearFullscreenBanner() {
        bannerTask?.cancel()
        bannerTask = nil
        showFullscreenBanner = false
    }

    public func setFullscreenKeyCaptureMode(_ mode: FullscreenKeyCaptureMode) {
        fullscreenKeyCaptureMode = mode
    }

    public func sendKeyboardReport(_ report: HIDKeyboardReport) {
        guard isKeyboardCaptureEnabled else { return }
        session.sendKeyboardReport(report)
    }

    public func sendMouseReport(_ report: HIDMouseAbsoluteReport) {
        guard isMouseCaptureEnabled else { return }
        session.sendMouseReport(report)
    }

    /// Releases input that is still held, bypassing the capture guard on purpose.
    ///
    /// A button or key held when capture is switched off would otherwise stay pressed on the host
    /// forever: every later report — including the release itself — is dropped by the guard above.
    /// Only pass reports that clear held state.
    /// The video area's size, in points on a screen of `scale`.
    public var carriesSound: Bool { (session as? RFBSession)?.carriesSound ?? false }

    public func setWindowSize(_ size: CGSize, scale: CGFloat) {
        (session as? RFBSession)?.setWindowSize(size, scale: scale)
    }

    public func sendInputRelease(mouse report: HIDMouseAbsoluteReport) {
        session.sendMouseReport(report)
    }

    public func sendInputRelease(keyboard report: HIDKeyboardReport) {
        session.sendKeyboardReport(report)
    }

    public func powerOn() {
        performPowerAction { try await $0.powerOn() }
    }

    public func powerOff() {
        performPowerAction { try await $0.powerOff() }
    }

    public func forceOff() {
        performPowerAction { try await $0.forceOff() }
    }

    public func resetPower() {
        performPowerAction { try await $0.reset() }
    }

    public func longPressPower() {
        performPowerAction { try await $0.longPressPower() }
    }

    private func attemptAutoConnect() {
        guard device.kvmType.requiresPasswordAuthentication else {
            connect(with: "")
            return
        }
        if let savedPassword = savedPassword(), !savedPassword.isEmpty {
            connect(with: savedPassword)
        } else {
            passwordPrompt = ""
        }
    }

    private func connect(with password: String) {
        renderCoordinator.stats.reset()
        session.connect(KVMSessionConfiguration(
            device: device,
            password: password,
            passwordAccount: keychainAccount()
        ))
    }

    private func savedPassword() -> String? {
        do {
            return try passwordStore.password(for: keychainAccount())
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func keychainAccount() -> String {
        KeychainPasswordAccount(
            scheme: device.scheme,
            host: device.host,
            port: device.port,
            username: device.username
        ).rawValue
    }

    private func flushVideo() {
        renderCoordinator.flush()
        videoSize = nil
        zoom.videoSize = nil
        zoom.cursorNormalized = nil
        zoom.reset()
    }

    private func performPowerAction(_ action: @escaping @Sendable (KVMPowerControl) async throws -> Void) {
        guard let powerControl else { return }
        Task {
            do {
                try await action(powerControl)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
