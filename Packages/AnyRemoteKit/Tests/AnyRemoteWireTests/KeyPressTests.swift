import AnyRemoteWire
import CoreGraphics
import Testing

struct KeyPressTests {
    @Test func modifiersGoDownInOrderAndUpInReverse() {
        // ⌃⌘Q: control, command, Q, command up, control up.
        let events = KeyPress(keyCode: 12, modifiers: [.command, .control]).events
        let control = CGEventFlags.maskControl.rawValue
        let both = control | CGEventFlags.maskCommand.rawValue
        #expect(events == [
            .flagsChanged(keyCode: 59, modifiers: control),
            .flagsChanged(keyCode: 55, modifiers: both),
            .key(keyCode: 12, down: true, isRepeat: false, modifiers: both),
            .key(keyCode: 12, down: false, isRepeat: false, modifiers: both),
            .flagsChanged(keyCode: 55, modifiers: control),
            .flagsChanged(keyCode: 59, modifiers: 0),
        ])
    }

    @Test func arrowsCarryTheKeyboardsArrowFlags() {
        // ⌃↑ (Mission Control) as a real keyboard sends it.
        let events = KeyPress(keyCode: 126, modifiers: .control).events
        let flags = CGEventFlags([.maskControl, .maskNumericPad, .maskSecondaryFn]).rawValue
        #expect(events[1] == .key(keyCode: 126, down: true, isRepeat: false, modifiers: flags))
        // The modifier events themselves don't.
        #expect(events.first == .flagsChanged(keyCode: 59, modifiers: CGEventFlags.maskControl.rawValue))
    }
}
