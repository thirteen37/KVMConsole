import KVMCore
import SwiftUI
import UIKit

struct VirtualKeyTap: Equatable {
    let id: UUID
    let usage: UInt8
    let transientModifier: UInt8
}

struct KeyboardCaptureView: UIViewRepresentable {
    let isEnabled: Bool
    let showsSoftwareKeyboard: Bool
    let extraModifierByte: UInt8
    let pendingVirtualKey: VirtualKeyTap?
    let onKeyboardReport: @MainActor (HIDKeyboardReport) -> Void
    let onKeyboardRelease: @MainActor (HIDKeyboardReport) -> Void
    let onMomentaryModifiersConsumed: @MainActor () -> Void
    let onSoftwareKeyboardDismissed: @MainActor () -> Void

    func makeUIView(context: Context) -> KeyboardCaptureUIView {
        let view = KeyboardCaptureUIView()
        view.onKeyboardReport = onKeyboardReport
        view.onKeyboardRelease = onKeyboardRelease
        view.onMomentaryModifiersConsumed = onMomentaryModifiersConsumed
        view.onSoftwareKeyboardDismissed = onSoftwareKeyboardDismissed
        view.isCaptureEnabled = isEnabled
        view.showsSoftwareKeyboard = showsSoftwareKeyboard
        view.extraModifierByte = extraModifierByte
        return view
    }

    func updateUIView(_ uiView: KeyboardCaptureUIView, context: Context) {
        uiView.onKeyboardReport = onKeyboardReport
        uiView.onKeyboardRelease = onKeyboardRelease
        uiView.onMomentaryModifiersConsumed = onMomentaryModifiersConsumed
        uiView.onSoftwareKeyboardDismissed = onSoftwareKeyboardDismissed
        uiView.isCaptureEnabled = isEnabled
        uiView.showsSoftwareKeyboard = showsSoftwareKeyboard
        uiView.extraModifierByte = extraModifierByte
        if isEnabled, !uiView.isFirstResponder {
            uiView.becomeFirstResponder()
        }
        if let pending = pendingVirtualKey, context.coordinator.lastVirtualKeyID != pending.id {
            context.coordinator.lastVirtualKeyID = pending.id
            uiView.sendVirtualKey(usage: pending.usage, transientModifier: pending.transientModifier)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var lastVirtualKeyID: UUID?
    }
}

final class KeyboardCaptureUIView: UIView, UIKeyInput {
    var isCaptureEnabled = false {
        didSet {
            if !isCaptureEnabled {
                virtualKeySequencer.cancelAll()
            }
        }
    }
    /// Off, the view stays first responder, so hardware keys still arrive, with an empty
    /// input view in the on-screen keyboard's place.
    var showsSoftwareKeyboard = false {
        didSet {
            guard showsSoftwareKeyboard != oldValue else { return }
            // Deferred: this is set from `updateUIView`, and the keyboard's animation
            // re-enters SwiftUI's update, which then never finishes.
            DispatchQueue.main.async { [weak self] in self?.reloadInputViews() }
        }
    }
    var extraModifierByte: UInt8 = 0
    var onKeyboardReport: (@MainActor (HIDKeyboardReport) -> Void)?
    var onKeyboardRelease: (@MainActor (HIDKeyboardReport) -> Void)?
    var onMomentaryModifiersConsumed: (@MainActor () -> Void)?
    /// The keyboard went away by its own means, such as the dismiss key on an iPad.
    var onSoftwareKeyboardDismissed: (@MainActor () -> Void)?

    // Text goes to the host key by key, so the keyboard must not alter it.
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no

    private let emptyInputView = UIView(frame: .zero)
    private let builder = HIDKeyboardReportBuilder()
    private let virtualKeySequencer = SynthesizedTapSequencer()

    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { showsSoftwareKeyboard ? nil : emptyInputView }
    var hasText: Bool { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // An iPad would otherwise add its own row of undo and paste buttons, which do nothing here.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardDidHide),
            name: UIResponder.keyboardDidHideNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, isCaptureEnabled {
            becomeFirstResponder()
        }
    }

    /// The keyboard can also leave while this view stays first responder.
    @objc private func keyboardDidHide(_ notification: Notification) {
        guard
            showsSoftwareKeyboard, isFirstResponder,
            let screen = window?.screen,
            let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
            // An iPad also sends this when its keyboard is undocked but still on screen.
            endFrame.minY >= screen.bounds.maxY,
            // The empty input view leaving sends this too, with no height.
            endFrame.height > 0
        else { return }
        onSoftwareKeyboardDismissed?()
    }

    override func resignFirstResponder() -> Bool {
        let wasShowingKeyboard = isFirstResponder && showsSoftwareKeyboard
        let resigned = super.resignFirstResponder()
        if resigned, wasShowingKeyboard {
            // Deferred: this can run inside a SwiftUI update, which must not change state.
            Task { @MainActor [weak self] in self?.onSoftwareKeyboardDismissed?() }
        }
        return resigned
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isCaptureEnabled else {
            super.pressesBegan(presses, with: event)
            return
        }
        virtualKeySequencer.flushPendingRelease()
        for press in presses {
            guard let usage = press.key?.keyCode.rawValue, let keyUsage = UInt8(exactly: usage) else { continue }
            if let bit = HIDModifierBit.bit(forHIDUsage: keyUsage) {
                emit(builder.modifierChanged(bit: bit, isPressed: true))
            } else {
                emit(withExtraModifiers(builder.keyDown(usage: keyUsage), eventModifiers: press.key?.modifierFlags ?? []))
                consumeMomentary()
            }
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isCaptureEnabled else {
            super.pressesEnded(presses, with: event)
            return
        }
        for press in presses {
            guard let usage = press.key?.keyCode.rawValue, let keyUsage = UInt8(exactly: usage) else { continue }
            if let bit = HIDModifierBit.bit(forHIDUsage: keyUsage) {
                emit(builder.modifierChanged(bit: bit, isPressed: false))
            } else {
                emit(withExtraModifiers(builder.keyUp(usage: keyUsage), eventModifiers: press.key?.modifierFlags ?? []))
            }
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard isCaptureEnabled else {
            super.pressesCancelled(presses, with: event)
            return
        }
        virtualKeySequencer.flushPendingRelease()
        emitRelease(builder.reset())
        super.pressesCancelled(presses, with: event)
    }

    func insertText(_ text: String) {
        guard isCaptureEnabled else { return }
        for character in text {
            guard let stroke = CharacterHIDMap.stroke(for: character) else { continue }
            sendVirtualKey(usage: stroke.usage, transientModifier: extraModifierByte | stroke.modifier)
            consumeMomentary()
        }
    }

    func deleteBackward() {
        guard isCaptureEnabled else { return }
        sendVirtualKey(usage: 0x2A, transientModifier: extraModifierByte)
        consumeMomentary()
    }

    func sendVirtualKey(usage: UInt8, transientModifier: UInt8) {
        // Combine synthesized modifier bits with whatever real modifiers the builder is
        // currently tracking, then on release drop only the synthesized bits — this keeps a
        // hardware modifier (e.g. held BT-keyboard Shift) asserted on the host and prevents
        // the synthesized one from sticking. The release re-reads the builder rather than
        // capturing it, so a hardware modifier pressed during the hold survives too.
        virtualKeySequencer.tap(
            down: { [weak self] in
                guard let self else { return }
                self.emit(HIDKeyboardReport(
                    modifier: self.builder.modifierByte | transientModifier,
                    keycodes: [usage]
                ))
            },
            up: { [weak self] in
                guard let self else { return }
                // The builder's current state, not an empty report: a hardware key pressed during
                // the hold is still down and must not be released along with the synthesized one.
                self.emitRelease(self.builder.currentReport)
            }
        )
    }

    private func withExtraModifiers(_ report: HIDKeyboardReport, eventModifiers: UIKeyModifierFlags) -> HIDKeyboardReport {
        HIDKeyboardReport(
            modifier: report.modifier | extraModifierByte | eventModifiers.hidModifierByte,
            keycodes: report.keycodes
        )
    }

    // UIView press handling runs on the main thread; assuming MainActor
    // isolation here keeps the call site synchronous and avoids the
    // run-loop hop that `Task { @MainActor in ... }` would impose on every
    // keystroke.
    private func emit(_ report: HIDKeyboardReport) {
        guard let onKeyboardReport else { return }
        MainActor.assumeIsolated {
            onKeyboardReport(report)
        }
    }

    /// Releases go through their own channel: by the time capture is switched off the guarded
    /// path drops everything, which would leave a key asserted — and auto-repeating — on the host.
    private func emitRelease(_ report: HIDKeyboardReport) {
        guard let onKeyboardRelease else { return }
        MainActor.assumeIsolated {
            onKeyboardRelease(report)
        }
    }

    private func consumeMomentary() {
        guard let onMomentaryModifiersConsumed else { return }
        MainActor.assumeIsolated {
            onMomentaryModifiersConsumed()
        }
    }
}

extension UIKeyModifierFlags {
    var hidModifierByte: UInt8 {
        var value: UInt8 = 0
        if contains(.control) { value |= HIDModifierBit.leftControl.rawValue }
        if contains(.shift) { value |= HIDModifierBit.leftShift.rawValue }
        if contains(.alternate) { value |= HIDModifierBit.leftAlt.rawValue }
        if contains(.command) { value |= HIDModifierBit.leftGUI.rawValue }
        return value
    }
}

enum CharacterHIDMap {
    static func stroke(for character: Character) -> (usage: UInt8, modifier: UInt8)? {
        if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 {
            return stroke(for: scalar)
        }
        return nil
    }

    private static func stroke(for scalar: UnicodeScalar) -> (usage: UInt8, modifier: UInt8)? {
        let shift = HIDModifierBit.leftShift.rawValue
        switch scalar.value {
        case 0x0A, 0x0D: return (0x28, 0)
        case 0x09: return (0x2B, 0)
        case 0x20: return (0x2C, 0)
        case 0x61...0x7A:
            return (UInt8(0x04 + scalar.value - 0x61), 0)
        case 0x41...0x5A:
            return (UInt8(0x04 + scalar.value - 0x41), shift)
        case 0x31...0x39:
            return (UInt8(0x1E + scalar.value - 0x31), 0)
        case 0x30:
            return (0x27, 0)
        default:
            return symbolMap[Character(scalar)]
        }
    }

    private static let symbolMap: [Character: (usage: UInt8, modifier: UInt8)] = [
        "-": (0x2D, 0), "_": (0x2D, HIDModifierBit.leftShift.rawValue),
        "=": (0x2E, 0), "+": (0x2E, HIDModifierBit.leftShift.rawValue),
        "[": (0x2F, 0), "{": (0x2F, HIDModifierBit.leftShift.rawValue),
        "]": (0x30, 0), "}": (0x30, HIDModifierBit.leftShift.rawValue),
        "\\": (0x31, 0), "|": (0x31, HIDModifierBit.leftShift.rawValue),
        ";": (0x33, 0), ":": (0x33, HIDModifierBit.leftShift.rawValue),
        "'": (0x34, 0), "\"": (0x34, HIDModifierBit.leftShift.rawValue),
        "`": (0x35, 0), "~": (0x35, HIDModifierBit.leftShift.rawValue),
        ",": (0x36, 0), "<": (0x36, HIDModifierBit.leftShift.rawValue),
        ".": (0x37, 0), ">": (0x37, HIDModifierBit.leftShift.rawValue),
        "/": (0x38, 0), "?": (0x38, HIDModifierBit.leftShift.rawValue),
        "!": (0x1E, HIDModifierBit.leftShift.rawValue),
        "@": (0x1F, HIDModifierBit.leftShift.rawValue),
        "#": (0x20, HIDModifierBit.leftShift.rawValue),
        "$": (0x21, HIDModifierBit.leftShift.rawValue),
        "%": (0x22, HIDModifierBit.leftShift.rawValue),
        "^": (0x23, HIDModifierBit.leftShift.rawValue),
        "&": (0x24, HIDModifierBit.leftShift.rawValue),
        "*": (0x25, HIDModifierBit.leftShift.rawValue),
        "(": (0x26, HIDModifierBit.leftShift.rawValue),
        ")": (0x27, HIDModifierBit.leftShift.rawValue)
    ]
}
