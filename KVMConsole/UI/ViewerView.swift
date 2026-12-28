import AppKit
import KVMCore
import OSLog
import SwiftUI

private let viewerLog = Logger(subsystem: "com.kvmconsole.app", category: "Viewer")

struct ViewerHostView: View {
    let deviceID: Device.ID?
    @EnvironmentObject private var devicesStore: SavedDevicesStore

    var body: some View {
        Group {
            if let deviceID, let device = devicesStore.device(id: deviceID) {
                ViewerView(
                    device: device,
                    onConnected: { devicesStore.markConnected($0) },
                    onAppleModeChange: { devicesStore.setAppleScreenSharingMode($1, for: $0) }
                )
                    .navigationTitle(device.name)
                    .navigationSubtitle(device.host)
            } else {
                missingDevice
            }
        }
        .frame(minWidth: 900, minHeight: 560)
    }

    private var missingDevice: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
            Text("Device not found")
                .font(.headline)
            Text("This device is no longer in your saved list.")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ViewerView: View {
    @StateObject private var model: ViewerViewModel
    @State private var window: NSWindow?
    @State private var coordinator: FullscreenKeyCaptureCoordinator?
    @State private var videoAreaSize: CGSize = .zero
    /// Off until the remembered frame is back, and in full screen, whose frame isn't the window's.
    @State private var remembersWindowFrame = false

    init(
        device: Device,
        onConnected: ((Device.ID) -> Void)? = nil,
        onAppleModeChange: ((Device.ID, Device.AppleScreenSharingMode) -> Void)? = nil
    ) {
        _model = StateObject(wrappedValue: ViewerViewModel(
            device: device,
            onConnected: onConnected,
            onAppleModeChange: onAppleModeChange
        ))
    }

    var body: some View {
        ZStack(alignment: .top) {
            videoArea
                .animation(.easeInOut(duration: 0.2), value: model.isReconnecting)

            if model.showFullscreenBanner {
                fullscreenBanner
                    .transition(.opacity)
                    .frame(maxHeight: .infinity, alignment: .top)
            }

            if model.passwordPrompt != nil {
                passwordPromptOverlay
            }

            if showsErrorOverlay {
                errorOverlay
            }
        }
        .background(WindowAccessor { newWindow in
            attachWindow(newWindow)
        })
        .toolbar { toolbarContent }
        // Slides over the video with the menu bar instead of pushing the video down.
        .windowToolbarFullScreenVisibility(.onHover)
        .animation(.easeInOut(duration: 0.25), value: model.showFullscreenBanner)
        .animation(.easeInOut(duration: 0.25), value: model.fullscreenKeyCaptureMode)
        .animation(.easeInOut(duration: 0.25), value: model.isKeyboardCaptureEnabled)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)) { note in
            rememberWindowFrame(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            rememberWindowFrame(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            guard let w = note.object as? NSWindow, w === window else { return }
            remembersWindowFrame = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            guard let w = note.object as? NSWindow, w === window else { return }
            handleEnterFullScreen()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard let w = note.object as? NSWindow, w === window else { return }
            handleExitFullScreen()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let w = note.object as? NSWindow, w === window else { return }
            cleanupWindowResources()
        }
    }

    private var videoArea: some View {
        ZStack {
            Color.black

            VideoRenderView(
                renderCoordinator: model.renderCoordinator,
                scale: model.zoom.scale,
                center: model.zoom.center,
                videoSize: model.videoSize
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                videoAreaSize = size
                reportWindowSize()
            }

            if model.isReconnecting {
                StaleFrameOverlay()
                    .transition(.opacity)
            }

            KeyboardCaptureView(
                isKeyboardEnabled: model.isStreaming && model.isKeyboardCaptureEnabled && !model.isFullscreen,
                isMouseEnabled: model.isStreaming && model.isMouseCaptureEnabled,
                localCursor: localCursor,
                isScrollInverted: model.isScrollInverted,
                allowsKeyRepeat: allowsKeyRepeat,
                videoSize: model.videoSize,
                zoom: model.zoom,
                onKeyboardReport: { report in model.sendKeyboardReport(report) },
                onMouseReport: { report in model.sendMouseReport(report) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            MinimapView(zoom: model.zoom) {
                MinimapVideoRenderView(renderCoordinator: model.renderCoordinator)
            }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .allowsHitTesting(false)
        }
    }

    private var localCursor: NSCursor? {
        guard model.device.kvmType.videoIncludesCursor else {
            return model.remoteCursor.flatMap(Self.cursor(for:)) ?? .arrow
        }
        return model.showsLocalCursor ? CaptureNSView.dotCursor : nil
    }

    /// One NSCursor per remote shape, so the cursor rect only resets when the shape changes.
    private static var cursors: [RemoteCursor: NSCursor] = [:]

    private static func cursor(for remote: RemoteCursor) -> NSCursor? {
        if let cursor = cursors[remote] { return cursor }
        guard let image = remote.cgImage else { return nil }
        let cursor = NSCursor(
            image: NSImage(cgImage: image, size: NSSize(width: remote.width, height: remote.height)),
            hotSpot: NSPoint(x: remote.hotspotX, y: remote.hotspotY)
        )
        cursors[remote] = cursor
        return cursor
    }

    private var allowsKeyRepeat: Bool {
        model.device.kvmType == .appleScreenSharing || model.device.kvmType == .vnc
    }

    /// Separates toolbar glass groups on macOS 26; earlier systems need nothing.
    @ToolbarContentBuilder
    private var groupSpacer: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        #endif
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $model.isKeyboardCaptureEnabled) {
                Label("Keyboard", systemImage: "keyboard")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isKeyboardCaptureEnabled
                  ? "Forwarding keyboard to host — click to stop"
                  : "Keyboard forwarding off — click to enable")

            Toggle(isOn: $model.isMouseCaptureEnabled) {
                Label("Mouse", systemImage: "cursorarrow")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isMouseCaptureEnabled
                  ? "Forwarding mouse to host — click to stop"
                  : "Mouse forwarding off — click to enable")

            Toggle(isOn: $model.isScrollInverted) {
                Label("Invert Scroll", systemImage: "arrow.up.arrow.down")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isScrollInverted
                  ? "Scroll direction inverted — click to use natural direction"
                  : "Natural scroll direction — click to invert")

            if model.device.kvmType.videoIncludesCursor {
                Toggle(isOn: $model.showsLocalCursor) {
                    Label("Local Cursor", systemImage: "smallcircle.filled.circle")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(model.showsLocalCursor
                      ? "Showing a local dot to aim with — click to hide it"
                      : "Local cursor hidden — click to show a dot that tracks the mouse without lag")
            }

            if model.carriesSound {
                Toggle(isOn: Binding(get: { !model.isSoundMuted }, set: { model.isSoundMuted = !$0 })) {
                    Label("Sound", systemImage: model.isSoundMuted ? "speaker.slash" : "speaker.wave.2")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(model.isSoundMuted
                      ? "The Mac's sound is muted in this window — click to play it"
                      : "Playing the Mac's sound (High Performance) — click to mute")
            }
        }

        groupSpacer

        // Statuses share one padded item; separate items would merge into the neighbouring
        // glass group on macOS 26 and run into its edge.
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 14) {
                Group {
                    if captureStatus == .limitedFullscreen {
                        Button { openAccessibilitySettings() } label: { captureStatusLabelView }
                            .buttonStyle(.plain)
                    } else {
                        captureStatusLabelView
                    }
                }
                .help(captureStatusHelp)

                if model.supportsHostStatus {
                    HostStatusIndicators(
                        status: model.hostStatus,
                        isActive: model.state == .streaming
                    )
                }

                // The figures say it is streaming; the state shows only without them.
                if model.state == .streaming, let stats = model.streamStats {
                    Text(stats.summary)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Frame rate · bitrate · round trip to the device")
                } else {
                    Label(model.state.displayText, systemImage: connectionSymbol)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(statusColor)
                        .help(model.state.displayText)
                }
            }
            .padding(.horizontal, 12)
        }

        groupSpacer

        ToolbarItemGroup(placement: .primaryAction) {
            if model.supportsPowerControl {
                Menu {
                    Button("On") { model.powerOn() }
                    Button("Off") { model.powerOff() }
                    Button("Force Off") { model.forceOff() }
                    Divider()
                    Button("Reset") { model.resetPower() }
                    Button("Long Press Power") { model.longPressPower() }
                } label: {
                    HostPowerLabel(status: model.hostStatus, isActive: model.state == .streaming)
                }
                .disabled(model.powerControl == nil)
                .help(model.hostStatus.powerDescription)
            }

            if model.supportsAppleModes {
                AppleModeMenu(model: model)
            }

            Button {
                if model.isStreaming {
                    model.disconnect()
                } else {
                    model.reconnect()
                }
            } label: {
                Label(
                    model.isStreaming ? "Disconnect" : "Reconnect",
                    systemImage: model.isStreaming ? "xmark.circle" : "arrow.clockwise"
                )
                .padding(.horizontal, 6)
            }
            .labelStyle(.titleAndIcon)
            .controlSize(.small)
            .help(model.isStreaming
                  ? "Disconnect from \(model.device.host)"
                  : "Reconnect to \(model.device.host)")
        }
    }

    private var fullscreenBanner: some View {
        Text(fullscreenBannerText)
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 60)
    }

    private var captureStatusLabelView: some View {
        Label(captureStatusLabel, systemImage: captureStatusSymbol)
            .font(.callout)
            .labelStyle(.iconOnly)
            .foregroundStyle(captureStatusForeground)
    }

    private var fullscreenBannerText: String {
        switch captureStatus {
        case .allKeys:
            return "Capturing all keys - triple-Esc to release"
        case .limitedFullscreen:
            return "Limited capture - Cmd+Space and system shortcuts won't reach the remote. Enable Accessibility in System Settings."
        case .limitedWindowed, .off:
            return "Keyboard capture off"
        }
    }

    private enum CaptureStatusDisplay {
        case allKeys           // fullscreen, Accessibility granted
        case limitedFullscreen // fullscreen, Accessibility not granted (actionable)
        case limitedWindowed   // windowed, capture on (normal, non-actionable)
        case off               // capture disabled
    }

    private var captureStatus: CaptureStatusDisplay {
        guard model.isKeyboardCaptureEnabled else { return .off }
        if model.isFullscreen {
            switch model.fullscreenKeyCaptureMode {
            case .allKeys: return .allKeys
            case .limited: return .limitedFullscreen
            case .off:     return .off
            }
        }
        return .limitedWindowed
    }

    private var captureStatusLabel: String {
        switch captureStatus {
        case .allKeys: return "All keys"
        case .limitedFullscreen, .limitedWindowed: return "Limited keys"
        case .off: return "Capture off"
        }
    }

    private var captureStatusSymbol: String {
        switch captureStatus {
        case .allKeys: return "keyboard.badge.ellipsis"
        case .limitedFullscreen: return "exclamationmark.triangle.fill"
        case .limitedWindowed: return "keyboard"
        case .off: return "keyboard.badge.eye"
        }
    }

    private var captureStatusForeground: Color {
        switch captureStatus {
        case .allKeys: return .green
        case .limitedFullscreen: return .orange
        case .limitedWindowed, .off: return .secondary
        }
    }

    private var captureStatusHelp: String {
        switch captureStatus {
        case .allKeys:
            return "All fullscreen keys are forwarded to the host"
        case .limitedFullscreen:
            return "Open Accessibility settings to allow all-key capture"
        case .limitedWindowed:
            return "System shortcuts (Cmd-Tab, Cmd-Space) aren't forwarded in a window"
        case .off:
            return "Keyboard forwarding is off"
        }
    }

    private var passwordPromptOverlay: some View {
        VStack(spacing: 12) {
            Text("Enter password for \(model.device.username)@\(model.device.host)")
                .font(.headline)
            SecureField("Password", text: $model.passwordInput)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { model.submitPassword() }

            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .lineLimit(3)
            }

            HStack {
                Button("Connect") { model.submitPassword() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.passwordInput.isEmpty)
            }
        }
        .padding(20)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 360)
    }

    private var showsErrorOverlay: Bool {
        model.state.errorMessage != nil && model.passwordPrompt == nil
    }

    private var errorOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.red)
            Text("Connection failed")
                .font(.headline)
            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
            Button {
                model.reconnect()
            } label: {
                Label("Reconnect", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusColor: Color {
        switch model.state {
        case .streaming: return .green
        case .error: return .red
        case .connecting: return .orange
        case .disconnected: return .secondary
        }
    }

    private var connectionSymbol: String {
        switch model.state {
        case .streaming: return "antenna.radiowaves.left.and.right"
        case .connecting: return "antenna.radiowaves.left.and.right"
        case .disconnected: return "antenna.radiowaves.left.and.right.slash"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private func attachWindow(_ newWindow: NSWindow?) {
        if let newWindow, newWindow !== window {
            restoreWindowFrame(of: newWindow)
        }
        window = newWindow
        guard let newWindow else {
            model.toggleFullscreen = nil
            return
        }
        newWindow.collectionBehavior.insert(.fullScreenPrimary)
        model.toggleFullscreen = { [weak newWindow] in
            newWindow?.toggleFullScreen(nil)
        }
    }

    private func restoreWindowFrame(of window: NSWindow) {
        remembersWindowFrame = false
        guard !window.styleMask.contains(.fullScreen) else { return }
        let frame = model.windowFrame
        if let frame { window.setFrame(from: frame) }
        // SwiftUI places a new window after its views join it, so the frame goes on again.
        DispatchQueue.main.async {
            if let frame { window.setFrame(from: frame) }
            remembersWindowFrame = true
            if model.reopensInFullscreen { enterFullScreenOnceVisible(window) }
        }
    }

    /// A window that isn't on screen yet ignores the request.
    private func enterFullScreenOnceVisible(_ window: NSWindow) {
        Task { [weak window] in
            for _ in 0..<40 {
                guard let window else { return }
                if window.isVisible {
                    // macOS may already have put it back itself, relaunching the app.
                    if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func rememberWindowFrame(_ note: Notification) {
        guard remembersWindowFrame, let w = note.object as? NSWindow, w === window,
              !w.styleMask.contains(.fullScreen) else { return }
        model.windowFrame = w.frameDescriptor
    }

    /// The size High Performance sizes the Mac's virtual display to. Each change restarts the
    /// stream, so in full screen it is the screen below the camera housing, whatever the view
    /// measures while the window animates.
    private func reportWindowSize() {
        var size = videoAreaSize
        if model.isFullscreen, let screen = window?.screen {
            let insets = screen.safeAreaInsets
            size = CGSize(
                width: screen.frame.width - insets.left - insets.right,
                height: screen.frame.height - insets.top - insets.bottom
            )
        }
        model.setWindowSize(size, scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func handleEnterFullScreen() {
        guard let window else { return }
        model.isFullscreen = true
        model.reopensInFullscreen = true
        reportWindowSize()
        let coord = FullscreenKeyCaptureCoordinator(
            isCapturing: { [model] in model.isKeyboardCaptureEnabled },
            allowsKeyRepeat: allowsKeyRepeat,
            onKeyboardReport: { [model] report in model.sendKeyboardReport(report) },
            onTripleEscape: { [model] in model.handleTripleEscape() },
            onCaptureModeChange: { [model] mode in model.setFullscreenKeyCaptureMode(mode) }
        )
        coord.start(window: window)
        coordinator = coord
        model.presentFullscreenBanner()
    }

    private func handleExitFullScreen() {
        coordinator?.stop()
        coordinator = nil
        model.isFullscreen = false
        // Closing a full-screen window can also end full screen; that one should reopen in it.
        DispatchQueue.main.async {
            if window?.isVisible == true { model.reopensInFullscreen = false }
        }
        remembersWindowFrame = true
        reportWindowSize()
        model.clearFullscreenBanner()
    }

    private func cleanupWindowResources() {
        viewerLog.info("Viewer window closing; cleaning up window resources")
        coordinator?.stop()
        coordinator = nil
        model.clearFullscreenBanner()
        model.disconnect()
    }

    private func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else { return }
        NSWorkspace.shared.open(url)
    }
}
