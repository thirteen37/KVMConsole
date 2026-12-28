import KVMCore
import SwiftUI

struct ModifierKeyState: Equatable {
    private(set) var momentaryBits: UInt8 = 0
    private(set) var lockedBits: UInt8 = 0

    var activeModifierByte: UInt8 {
        momentaryBits | lockedBits
    }

    mutating func toggleMomentary(_ bit: UInt8) {
        if momentaryBits & bit == bit {
            momentaryBits &= ~bit
        } else {
            momentaryBits |= bit
        }
    }

    mutating func toggleLocked(_ bit: UInt8) {
        if lockedBits & bit == bit {
            lockedBits &= ~bit
        } else {
            lockedBits |= bit
            momentaryBits &= ~bit
        }
    }

    mutating func consumeMomentary() {
        momentaryBits = 0
    }
}

/// The keys an on-screen keyboard lacks, in a row above it: the command keys, a scrolling
/// row of the other modifiers, then the arrow pad and the key that hides the keyboard.
/// With the keyboard hidden, `ShowKeyboardButton` takes its place.
struct ModifierKeyBar: View {
    static let height: CGFloat = 48
    static let keyWidth: CGFloat = 40

    @Binding var state: ModifierKeyState
    /// Sends one key press: its HID usage and the modifiers held with it.
    let onAction: (UInt8, UInt8) -> Void
    let onHideKeyboard: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                ModifierButton(title: "Command", symbol: "command", bit: .leftGUI, state: $state)
                ModifierButton(title: "Windows", symbol: "square.grid.2x2", bit: .rightGUI, state: $state)
            }
            .keyGroup()

            ViewThatFits(in: .horizontal) {
                middleKeys.keyGroup()
                ScrollingKeyGroup { middleKeys }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                ArrowPad(state: $state, onAction: onAction)
                Button(action: onHideKeyboard) {
                    KeySymbol(name: "keyboard.chevron.compact.down")
                }
                .accessibilityLabel("Hide Keyboard")
            }
            .keyGroup()
        }
        .buttonStyle(.plain)
    }

    private var middleKeys: some View {
        HStack(spacing: 0) {
            actionButton("Escape", symbol: "escape", usage: 0x29)
            ModifierButton(title: "Control", symbol: "control", bit: .leftControl, state: $state)
            ModifierButton(title: "Option or Alt", symbol: "option", bit: .leftAlt, state: $state)
            ModifierButton(title: "Shift", symbol: "shift", bit: .leftShift, state: $state)
            actionButton("Tab", symbol: "arrow.right.to.line", usage: 0x2B)
        }
    }

    private func actionButton(_ title: String, symbol: String, usage: UInt8) -> some View {
        Button {
            onAction(usage, state.activeModifierByte)
            state.consumeMomentary()
        } label: {
            KeySymbol(name: symbol)
        }
        .accessibilityLabel(title)
    }
}

/// What is left of the bar while the keyboard is hidden.
struct ShowKeyboardButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            KeySymbol(name: "keyboard")
        }
        .buttonStyle(.plain)
        .keyGroup()
        .accessibilityLabel("Show Keyboard")
    }
}

private struct KeySymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 20))
            .frame(width: ModifierKeyBar.keyWidth, height: ModifierKeyBar.height)
            .contentShape(.rect)
    }
}

private extension View {
    func keyGroup() -> some View {
        padding(.horizontal, 4)
            .glassEffect(.regular, in: .capsule)
    }
}

/// A key group too wide for its space. The keys fade out at an end that has more to show.
private struct ScrollingKeyGroup<Keys: View>: View {
    @ViewBuilder let keys: Keys
    @State private var hiddenEnds = HiddenEnds()

    private struct HiddenEnds: Equatable {
        var leading = false
        var trailing = false
    }

    var body: some View {
        ScrollView(.horizontal) {
            keys.padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .frame(height: ModifierKeyBar.height)
        .onScrollGeometryChange(for: HiddenEnds.self) { geometry in
            HiddenEnds(
                leading: geometry.visibleRect.minX > 1,
                trailing: geometry.visibleRect.maxX < geometry.contentSize.width - 1
            )
        } action: { _, ends in
            hiddenEnds = ends
        }
        .mask {
            HStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(hiddenEnds.leading ? 0 : 1), .black],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 32)
                Color.black
                LinearGradient(
                    colors: [.black, .black.opacity(hiddenEnds.trailing ? 0 : 1)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 32)
            }
        }
        .clipShape(.capsule)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct ModifierButton: View {
    let title: String
    let symbol: String
    let bit: HIDModifierBit
    @Binding var state: ModifierKeyState
    // Long-press fires while the finger is still down; the Button's tap fires on release.
    // Suppress that trailing tap so a long-press only toggles the lock, not the momentary bit.
    @State private var suppressNextTap = false

    var body: some View {
        let isActive = state.activeModifierByte & bit.rawValue != 0
        let isLocked = state.lockedBits & bit.rawValue != 0
        Button {
            if suppressNextTap {
                suppressNextTap = false
            } else {
                state.toggleMomentary(bit.rawValue)
            }
        } label: {
            KeySymbol(name: symbol)
                .background {
                    if isActive {
                        Circle().fill(Color.accentColor)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .padding(3)
                            .background(.black, in: .circle)
                            .padding(.top, 2)
                    }
                }
        }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
            state.toggleLocked(bit.rawValue)
            suppressNextTap = true
        })
        .accessibilityLabel(title)
        .accessibilityValue(isLocked ? "Locked" : (isActive ? "On" : "Off"))
        .accessibilityAction(named: isLocked ? "Unlock" : "Lock") {
            state.toggleLocked(bit.rawValue)
        }
    }
}
