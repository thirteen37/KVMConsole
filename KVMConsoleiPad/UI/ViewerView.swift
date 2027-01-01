import KVMCore
import SwiftUI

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
            } else {
                missingDevice
            }
        }
    }

    private var missingDevice: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
            Text("Device not found")
                .font(.headline)
            Text("This device is no longer in your saved list.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ViewerView: View {
    @StateObject private var model: ViewerViewModel
    @StateObject private var keyboardObserver = PhysicalKeyboardObserver()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var modifierState = ModifierKeyState()
    @State private var showsKeyboard = false
    @State private var isToolbarRequested = false
    @Environment(\.viewerTopInset) private var topInset
    @State private var pendingVirtualKey: VirtualKeyTap?
    // True only while a stream was paused because THIS window went to the background,
    // so we auto-resume on return without reviving a manually-disconnected session.
    @State private var pausedForBackground = false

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
        ZStack(alignment: .bottom) {
            // The toolbar slides over the picture instead of resizing it: High Performance's
            // display follows an iPad window's size, and each change stops its stream.
            videoArea
                .animation(.easeInOut(duration: 0.2), value: model.isReconnecting)
                .padding(.top, topInset)
                .ignoresSafeArea(.container, edges: .top)

            if model.passwordPrompt != nil {
                passwordPromptOverlay
            }

            if showsErrorOverlay {
                errorOverlay
            }

            keyboardBar
                .padding(Self.keyboardBarInset)
                .animation(.easeInOut(duration: 0.2), value: keyboardBarMode)

            if !showsToolbar {
                ShowToolbarButton { setToolbarRequested(true) }
                    .padding(ShowToolbarButton.inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: ShowToolbarButton.alignment)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showsToolbar)
        .background(Color.black)
        .toolbarVisibility(showsToolbar ? .visible : .hidden, for: .navigationBar)
        // It lies over the picture, which can be any colour.
        .toolbarBackground(.black.opacity(0.75), for: .navigationBar)
        .toolbarBackgroundVisibility(hasPicture ? .visible : .automatic, for: .navigationBar)
        // White title and buttons, which show on black and on the bar's dark background.
        .preferredColorScheme(.dark)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if DeviceIdiom.isPhone {
                phoneToolbarContent
            } else {
                toolbarContent
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhase(newPhase)
        }
        .onChange(of: keyboardBarMode) { _, mode in
            // A modifier still locked would go on applying with no key left to show or unlock it.
            if mode != .keys { modifierState = ModifierKeyState() }
        }
        .onChange(of: hasPicture) { _, hasPicture in
            // The next connection starts with the toolbar out of the way again.
            if !hasPicture { isToolbarRequested = false }
        }
        .onDisappear {
            model.disconnect()
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        let sessionIsLive = model.isStreaming || model.state == .connecting
        switch ScenePhasePausePolicy.action(
            phase: phase,
            sessionIsLive: sessionIsLive,
            isPaused: pausedForBackground
        ) {
        case .pause:
            pausedForBackground = true
            model.disconnect()
        case .resume:
            pausedForBackground = false
            model.reconnect()
        case .none:
            break
        }
    }

    private static let keyboardBarInset: CGFloat = 8

    /// High Performance's display on an iPhone, either way up: an ordinary Mac desktop, as
    /// one of the phone's own size and shape shows too little, too large.
    private static let phoneDesktopSize = CGSize(width: 1600, height: 1000)

    private var hasPicture: Bool {
        model.isStreaming || model.isReconnecting
    }

    private var showsToolbar: Bool {
        ViewerToolbarPolicy.isShown(hasPicture: hasPicture, isRequested: isToolbarRequested)
    }

    private func setToolbarRequested(_ isRequested: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) { isToolbarRequested = isRequested }
    }

    private var canSendKeys: Bool {
        model.isStreaming && model.isKeyboardCaptureEnabled
    }

    private var keyboardBarMode: KeyboardBarMode {
        KeyboardBarMode.resolve(
            canSendKeys: canSendKeys,
            keyboardShown: showsKeyboard,
            physicalKeyboardConnected: keyboardObserver.isConnected
        )
    }

    private var keyboardBar: some View {
        ZStack(alignment: .bottomTrailing) {
            switch keyboardBarMode {
            case .hidden:
                EmptyView()
            case .showButton:
                ShowKeyboardButton { showsKeyboard = true }
                    .transition(.opacity)
            case .keys:
                ModifierKeyBar(state: $modifierState) { usage, modifier in
                    sendVirtualKey(usage: usage, modifier: modifier)
                } onHideKeyboard: {
                    showsKeyboard = false
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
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
            .background {
                // The size without the keyboard: High Performance's display follows this, and
                // each change stops its stream for a moment.
                Color.clear
                    .ignoresSafeArea(.keyboard)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        if DeviceIdiom.isPhone {
                            model.setWindowSize(Self.phoneDesktopSize, scale: displayScale)
                        } else {
                            model.setWindowSize(size, scale: displayScale)
                        }
                    }
            }

            if model.isReconnecting {
                StaleFrameOverlay()
                    .transition(.opacity)
            }

            PointerCaptureView(
                isEnabled: model.isStreaming && model.isMouseCaptureEnabled,
                isScrollInverted: model.isScrollInverted,
                videoSize: model.videoSize,
                zoom: model.zoom,
                onMouseReport: { report in model.sendMouseReport(report) },
                onMouseRelease: { report in model.sendInputRelease(mouse: report) },
                onTouchDown: {
                    if isToolbarRequested { setToolbarRequested(false) }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            KeyboardCaptureView(
                isEnabled: canSendKeys,
                showsSoftwareKeyboard: showsKeyboard && canSendKeys,
                extraModifierByte: modifierState.activeModifierByte,
                pendingVirtualKey: pendingVirtualKey,
                onKeyboardReport: { report in model.sendKeyboardReport(report) },
                onKeyboardRelease: { report in model.sendInputRelease(keyboard: report) },
                onMomentaryModifiersConsumed: { modifierState.consumeMomentary() },
                onSoftwareKeyboardDismissed: { showsKeyboard = false }
            )
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)

            LocalCursorView(
                isVisible: showsLocalCursor,
                videoSize: model.videoSize,
                zoom: model.zoom
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            MinimapView(zoom: model.zoom, maxSize: DeviceIdiom.isPhone ? 120 : 200) {
                MinimapVideoRenderView(renderCoordinator: model.renderCoordinator)
            }
                .padding(12)
                .padding(.top, minimapTopClearance)
                .padding(.bottom, minimapBottomClearance)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: DeviceIdiom.isPhone ? .topTrailing : .bottomTrailing)
                .allowsHitTesting(false)
        }
    }

    /// Keeps an iPad's minimap above the bar in the same corner; an iPhone's is at the top.
    private var minimapBottomClearance: CGFloat {
        DeviceIdiom.isPhone || keyboardBarMode == .hidden ? 0 : ModifierKeyBar.height + Self.keyboardBarInset
    }

    /// Keeps an iPhone's minimap below the toolbar's button in the same corner.
    private var minimapTopClearance: CGFloat {
        DeviceIdiom.isPhone ? ShowToolbarButton.size.height + ShowToolbarButton.inset : 0
    }

    private var showsLocalCursor: Bool {
        model.isStreaming
            && model.isMouseCaptureEnabled
            && (model.device.kvmType == .appleScreenSharing || model.device.kvmType == .vnc)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text(model.device.name)
                    .font(.headline)
                Text(model.device.host)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Toggle(isOn: $model.isKeyboardCaptureEnabled) {
                Label("Keyboard", systemImage: "keyboard")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isKeyboardCaptureEnabled
                  ? "Forwarding keyboard to host — tap to stop"
                  : "Keyboard forwarding off — tap to enable")

            Toggle(isOn: $model.isMouseCaptureEnabled) {
                Label("Mouse", systemImage: "cursorarrow")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isMouseCaptureEnabled
                  ? "Forwarding mouse to host — tap to stop"
                  : "Mouse forwarding off — tap to enable")

            Toggle(isOn: $model.isScrollInverted) {
                Label("Invert Scroll", systemImage: "arrow.up.arrow.down")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.isScrollInverted
                  ? "Scroll direction inverted — tap to use natural direction"
                  : "Natural scroll direction — tap to invert")

            if model.carriesSound {
                Toggle(isOn: Binding(get: { !model.isSoundMuted }, set: { model.isSoundMuted = !$0 })) {
                    Label("Sound", systemImage: model.isSoundMuted ? "speaker.slash" : "speaker.wave.2")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(model.isSoundMuted
                      ? "The Mac's sound is muted in this window — tap to play it"
                      : "Playing the Mac's sound (High Performance) — tap to mute")
            }
        }

        #if compiler(>=6.2)
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        #endif

        ToolbarItem(placement: .topBarTrailing) {
            HStack(spacing: 14) {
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
                    HStack(spacing: 4) {
                        Image(systemName: connectionSymbol)
                            .foregroundStyle(statusColor)
                        Text(model.state.displayText)
                            .font(.callout)
                    }
                }
            }
            .padding(.horizontal, 12)
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.supportsPowerControl {
                Menu {
                    powerButtons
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

            if hasPicture {
                hideToolbarButton
                    .labelStyle(.iconOnly)
            }
        }
    }

    /// An iPhone's bar has room for the title and one menu.
    @ToolbarContentBuilder
    private var phoneToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text(model.device.name)
                    .font(.headline)
                Text(model.streamStats?.summary ?? model.state.displayText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                phoneMenuContent
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    @ViewBuilder
    private var phoneMenuContent: some View {
        if model.supportsHostStatus, model.state == .streaming {
            let host = HostStatusIndicators(status: model.hostStatus, isActive: true)
            Section {
                Text(model.hostStatus.powerDescription)
                Text(host.hdmiTooltip)
            }
        }

        Section {
            Toggle(isOn: $model.isKeyboardCaptureEnabled) {
                Label("Send Keyboard", systemImage: "keyboard")
            }
            Toggle(isOn: $model.isMouseCaptureEnabled) {
                Label("Send Mouse", systemImage: "cursorarrow")
            }
            Toggle(isOn: $model.isScrollInverted) {
                Label("Invert Scroll", systemImage: "arrow.up.arrow.down")
            }
            if model.carriesSound {
                Toggle(isOn: Binding(get: { !model.isSoundMuted }, set: { model.isSoundMuted = !$0 })) {
                    Label("Sound", systemImage: "speaker.wave.2")
                }
            }
        }

        if model.supportsPowerControl {
            Menu {
                powerButtons
            } label: {
                Label("Power", systemImage: "power")
            }
            .disabled(model.powerControl == nil)
        }

        if model.supportsAppleModes {
            AppleModePicker(model: model)
                .pickerStyle(.menu)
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
        }

        if hasPicture {
            hideToolbarButton
        }
    }

    /// Touching the picture hides the toolbar too, but also clicks there.
    private var hideToolbarButton: some View {
        Button {
            setToolbarRequested(false)
        } label: {
            Label("Hide Toolbar", systemImage: "chevron.up")
        }
    }

    @ViewBuilder
    private var powerButtons: some View {
        Button("On") { model.powerOn() }
        Button("Off") { model.powerOff() }
        Button("Force Off") { model.forceOff() }
        Divider()
        Button("Reset") { model.resetPower() }
        Button("Long Press Power") { model.longPressPower() }
    }

    private var passwordPromptOverlay: some View {
        VStack(spacing: 12) {
            Text("Enter password for \(model.device.username)@\(model.device.host)")
                .font(.headline)
            SecureField("Password", text: $model.passwordInput)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.go)
                .onSubmit { model.submitPassword() }

            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .lineLimit(3)
            }

            HStack {
                Button("Connect") { model.submitPassword() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.passwordInput.isEmpty)
            }
        }
        .padding(20)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 16)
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
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 16)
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

    private func sendVirtualKey(usage: UInt8, modifier: UInt8) {
        pendingVirtualKey = VirtualKeyTap(id: UUID(), usage: usage, transientModifier: modifier)
    }
}
