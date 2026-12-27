import KVMCore
import SwiftUI

enum ArrowDirection: CaseIterable {
    case up, down, left, right

    /// Nil while the drag is too close to the centre to mean a direction.
    init?(translation: CGSize, deadZone: CGFloat = 10) {
        let (dx, dy) = (translation.width, translation.height)
        guard max(abs(dx), abs(dy)) >= deadZone else { return nil }
        if abs(dx) > abs(dy) {
            self = dx > 0 ? .right : .left
        } else {
            self = dy > 0 ? .down : .up
        }
    }

    var usage: UInt8 {
        switch self {
        case .right: 0x4F
        case .left: 0x50
        case .down: 0x51
        case .up: 0x52
        }
    }

    var title: String {
        switch self {
        case .up: "Up Arrow"
        case .down: "Down Arrow"
        case .left: "Left Arrow"
        case .right: "Right Arrow"
        }
    }
}

/// Turns a drag on the arrow pad into arrow presses: one as soon as the drag picks a
/// direction, so a flick is a single arrow, then repeats for as long as it is held.
@MainActor
final class ArrowRepeater {
    private static let repeatDelay = Duration.milliseconds(400)
    // Longer than a synthesized press is held, so repeats don't queue up behind each other.
    private static let repeatInterval = Duration.milliseconds(90)

    private let sleep: @Sendable (Duration) async throws -> Void
    private var send: ((ArrowDirection) -> Void)?
    private var direction: ArrowDirection?
    private var hasSent = false
    private var repeatTask: Task<Void, Never>?

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    var isActive: Bool { send != nil }

    func begin(send: @escaping (ArrowDirection) -> Void) {
        end()
        self.send = send
    }

    func move(to translation: CGSize) {
        guard let send else { return }
        let newDirection = ArrowDirection(translation: translation)
        guard newDirection != direction else { return }
        direction = newDirection
        repeatTask?.cancel()
        repeatTask = nil
        guard let newDirection else { return }

        hasSent = true
        send(newDirection)
        repeatTask = Task { [weak self, sleep] in
            var delay = Self.repeatDelay
            while true {
                try? await sleep(delay)
                guard !Task.isCancelled, let self else { return }
                self.send?(newDirection)
                delay = Self.repeatInterval
            }
        }
    }

    /// Returns whether the drag sent any arrow. Safe to call more than once.
    @discardableResult
    func end() -> Bool {
        defer { hasSent = false }
        repeatTask?.cancel()
        repeatTask = nil
        send = nil
        direction = nil
        return hasSent
    }
}

/// A joystick for the arrow keys: drag or flick from anywhere on it.
struct ArrowPad: View {
    @Binding var state: ModifierKeyState
    let onAction: (UInt8, UInt8) -> Void

    @State private var repeater = ArrowRepeater()
    // Gesture state, because it resets even when the system cancels the drag, which skips
    // `onEnded` and would otherwise leave an arrow repeating on the host.
    @GestureState private var drag: CGSize?

    private static let diameter: CGFloat = 30

    var body: some View {
        ZStack {
            Circle().strokeBorder(lineWidth: 1.5)
            ForEach(ArrowDirection.allCases, id: \.self) { direction in
                Image(systemName: direction.markSymbol)
                    .font(.system(size: 5))
                    .offset(direction.offset(by: 10.5))
            }
            Circle()
                .frame(width: 11, height: 11)
                .offset(knobOffset)
                .animation(.snappy(duration: 0.12), value: knobOffset)
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .frame(width: ModifierKeyBar.keyWidth, height: ModifierKeyBar.height)
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($drag) { value, drag, _ in drag = value.translation }
                .onChanged { value in
                    if !repeater.isActive {
                        // The modifiers the drag began with hold for all of it, so that
                        // Shift and a held arrow keeps extending a selection.
                        let modifier = state.activeModifierByte
                        repeater.begin { onAction($0.usage, modifier) }
                    }
                    repeater.move(to: value.translation)
                }
                .onEnded { value in
                    repeater.move(to: value.translation)
                    finish()
                }
        )
        .onChange(of: drag == nil) { _, isOver in
            if isOver { finish() }
        }
        .onDisappear { finish() }
        .accessibilityElement()
        .accessibilityLabel("Arrow Keys")
        .accessibilityActions {
            ForEach(ArrowDirection.allCases, id: \.self) { direction in
                Button(direction.title) {
                    onAction(direction.usage, state.activeModifierByte)
                    state.consumeMomentary()
                }
            }
        }
    }

    private func finish() {
        if repeater.end() { state.consumeMomentary() }
    }

    private var knobOffset: CGSize {
        drag.flatMap { ArrowDirection(translation: $0) }?.offset(by: 5) ?? .zero
    }
}

private extension ArrowDirection {
    var markSymbol: String {
        switch self {
        case .up: "arrowtriangle.up.fill"
        case .down: "arrowtriangle.down.fill"
        case .left: "arrowtriangle.left.fill"
        case .right: "arrowtriangle.right.fill"
        }
    }

    func offset(by distance: CGFloat) -> CGSize {
        switch self {
        case .up: CGSize(width: 0, height: -distance)
        case .down: CGSize(width: 0, height: distance)
        case .left: CGSize(width: -distance, height: 0)
        case .right: CGSize(width: distance, height: 0)
        }
    }
}
