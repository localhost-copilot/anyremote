import AnyRemoteWire
import AppKit
import Carbon.HIToolbox

/// The other Mac's system shortcuts, sent on request. Keys like ⌘Tab,
/// ⌘Space, ⌃↑ or ⌃⌘Q are taken by this Mac's window server before any app
/// sees them, so they can't simply be typed into a remote window. A full
/// desktop can capture them (Send System Shortcuts to Desktop); these are
/// for when that's off, and for finding them at all.
struct RemoteShortcut: Identifiable, Sendable {
    let id: String
    let title: String
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    /// Whether it means anything for app windows, which show none of the
    /// other Mac's screen: its app switcher, Spotlight or Mission Control
    /// would appear where nobody looks.
    let forAppWindows: Bool

    /// The menu groups, in order.
    static let groups: [[RemoteShortcut]] = [
        [
            RemoteShortcut(id: "switcher", title: String(localized: "Switch to Previous App"),
                           keyCode: UInt16(kVK_Tab), modifiers: .command, forAppWindows: false),
            RemoteShortcut(id: "spotlight", title: String(localized: "Spotlight"),
                           keyCode: UInt16(kVK_Space), modifiers: .command, forAppWindows: false),
        ],
        [
            RemoteShortcut(id: "missionControl", title: String(localized: "Mission Control"),
                           keyCode: UInt16(kVK_UpArrow), modifiers: .control, forAppWindows: false),
            RemoteShortcut(id: "appWindows", title: String(localized: "Application Windows"),
                           keyCode: UInt16(kVK_DownArrow), modifiers: .control, forAppWindows: false),
            RemoteShortcut(id: "spaceLeft", title: String(localized: "Move Left a Space"),
                           keyCode: UInt16(kVK_LeftArrow), modifiers: .control, forAppWindows: false),
            RemoteShortcut(id: "spaceRight", title: String(localized: "Move Right a Space"),
                           keyCode: UInt16(kVK_RightArrow), modifiers: .control, forAppWindows: false),
        ],
        [
            RemoteShortcut(id: "screenshot", title: String(localized: "Screenshot"),
                           keyCode: UInt16(kVK_ANSI_3), modifiers: [.shift, .command], forAppWindows: false),
            RemoteShortcut(id: "screenshotArea", title: String(localized: "Screenshot of an Area"),
                           keyCode: UInt16(kVK_ANSI_4), modifiers: [.shift, .command], forAppWindows: false),
            RemoteShortcut(id: "screenshotOptions", title: String(localized: "Screenshot and Recording Options"),
                           keyCode: UInt16(kVK_ANSI_5), modifiers: [.shift, .command], forAppWindows: false),
        ],
        [
            RemoteShortcut(id: "forceQuit", title: String(localized: "Force Quit Applications…"),
                           keyCode: UInt16(kVK_Escape), modifiers: [.option, .command], forAppWindows: false),
            // Locking the other Mac matters however it's shown.
            RemoteShortcut(id: "lock", title: String(localized: "Lock Screen"),
                           keyCode: UInt16(kVK_ANSI_Q), modifiers: [.control, .command], forAppWindows: true),
        ],
    ]

    static let lockScreen = groups.joined().first { $0.id == "lock" }

    /// The keys as the system writes them, e.g. ⌃⌘Q.
    var glyphs: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        let key: String = switch Int(keyCode) {
        case kVK_Tab: "⇥"
        case kVK_Space: String(localized: "Space")
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_Escape: "⎋"
        case kVK_ANSI_3: "3"
        case kVK_ANSI_4: "4"
        case kVK_ANSI_5: "5"
        case kVK_ANSI_Q: "Q"
        default: "?"
        }
        return text + key
    }

    /// The press as input events for the other Mac (see `KeyPress`).
    var events: [InputEvent] {
        var keys: KeyPress.Modifiers = []
        if modifiers.contains(.control) { keys.insert(.control) }
        if modifiers.contains(.option) { keys.insert(.option) }
        if modifiers.contains(.shift) { keys.insert(.shift) }
        if modifiers.contains(.command) { keys.insert(.command) }
        return KeyPress(keyCode: keyCode, modifiers: keys).events
    }

    /// Sends the press to the window's Mac, a moment between events as when
    /// typed: the window server may drop a hot key whose events arrive at once.
    @MainActor
    func send(to target: any RemoteKeyTarget) {
        let events = events
        Task { @MainActor [weak target] in
            for event in events {
                guard let target else { return }
                target.sendInput(event)
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
    }

    /// A menu title with the keys aligned on the right, shown but not bound:
    /// as a real key equivalent, this Mac would take ⌘Space for itself.
    var menuTitle: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: 260)]
        let text = NSMutableAttributedString(string: title + "\t", attributes: [
            .font: NSFont.menuFont(ofSize: 0), .paragraphStyle: style,
        ])
        text.append(NSAttributedString(string: glyphs, attributes: [
            .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]))
        return text
    }
}

/// A shortcut as a menu item's represented object.
final class RemoteShortcutBox: NSObject {
    let value: RemoteShortcut
    init(_ value: RemoteShortcut) { self.value = value }
}
