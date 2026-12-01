import Foundation

/// A key pressed with modifiers, as the input events a keyboard makes for
/// it: each modifier down, the key down and up, the modifiers up again.
/// The window server matches its shortcuts (⌘Tab, ⌃↑, ⌃⌘Q…) on that
/// sequence, not on a lone key event that carries modifier flags.
public struct KeyPress: Equatable, Sendable {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    /// The macOS virtual key code.
    public var keyCode: UInt16
    public var modifiers: Modifiers

    public init(keyCode: UInt16, modifiers: Modifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Pressing order: the left modifier key's code and its CGEventFlags bit.
    private static let modifierKeys: [(Modifiers, keyCode: UInt16, flag: UInt64)] = [
        (.control, 59, 0x40000),
        (.option, 58, 0x80000),
        (.shift, 56, 0x20000),
        (.command, 55, 0x100000),
    ]
    /// CGEventFlags a real keyboard adds to its arrow keys: numeric pad and Fn.
    private static let arrowFlags: UInt64 = 0x200000 | 0x800000
    /// Left, right, down, up.
    private static let arrowKeys: ClosedRange<UInt16> = 123...126

    public var events: [InputEvent] {
        let pressed = Self.modifierKeys.filter { modifiers.contains($0.0) }
        var flags: UInt64 = 0
        var events: [InputEvent] = []
        for modifier in pressed {
            flags |= modifier.flag
            events.append(.flagsChanged(keyCode: modifier.keyCode, modifiers: flags))
        }
        let keyFlags = Self.arrowKeys.contains(keyCode) ? flags | Self.arrowFlags : flags
        events.append(.key(keyCode: keyCode, down: true, isRepeat: false, modifiers: keyFlags))
        events.append(.key(keyCode: keyCode, down: false, isRepeat: false, modifiers: keyFlags))
        for modifier in pressed.reversed() {
            flags &= ~modifier.flag
            events.append(.flagsChanged(keyCode: modifier.keyCode, modifiers: flags))
        }
        return events
    }
}
