import AppKit
import SwiftUI

// Quick controls for one connected Mac: what changes while working with it
// (sound, microphone, video, the desktop's keyboard and sizing), as opposed
// to Settings, which is set once. The same controls are reached from a full
// desktop's title bar, the picker's toolbar, the menu bar panel and the
// Remote menu (app windows have no chrome of their own), and they all act
// on, and are kept for, that one Mac.

/// The speaker symbol for a Mac's sound as it plays here.
enum SoundSymbol {
    @MainActor
    static func name(for connection: HostConnection, sharing: Bool) -> String {
        guard sharing, !connection.soundMuted else { return "speaker.slash.fill" }
        switch connection.soundVolume {
        case ..<0.001: return "speaker.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    static func microphone(muted: Bool) -> String { muted ? "mic.slash.fill" : "mic.fill" }
}

/// Follows the global settings the controls depend on; they aren't observable.
@MainActor
@Observable
final class GlobalSharingState {
    static let shared = GlobalSharingState()
    private(set) var sound = SoundSharing.isEnabled
    private(set) var microphone = MicrophoneSharing.isEnabled
    private(set) var statistics = StatisticsPreferences.isShown
    private(set) var fitsWindow = DesktopPreferences.fitsWindow
    private(set) var capturesShortcuts = DesktopPreferences.capturesSystemShortcuts

    private init() {
        let names: [Notification.Name] = [SoundSharing.changed, MicrophoneSharing.changed,
                                          .statisticsPreferenceChanged, .desktopPreferencesChanged]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    private func reload() {
        sound = SoundSharing.isEnabled
        microphone = MicrophoneSharing.isEnabled
        statistics = StatisticsPreferences.isShown
        fitsWindow = DesktopPreferences.fitsWindow
        capturesShortcuts = DesktopPreferences.capturesSystemShortcuts
    }
}

/// Mute button and volume slider for a Mac's sound.
struct SoundRow: View {
    let connection: HostConnection
    private var global: GlobalSharingState { .shared }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                connection.setSound(muted: !connection.soundMuted)
            } label: {
                Image(systemName: SoundSymbol.name(for: connection, sharing: global.sound))
                    .frame(width: 22, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .help(connection.soundMuted ? "Unmute" : "Mute")
            .disabled(!global.sound)
            // Moving the slider unmutes, as with the Mac's own volume.
            Slider(value: Binding(get: { connection.soundMuted ? 0 : connection.soundVolume },
                                  set: { connection.setSound(volume: $0, muted: false) }),
                   in: 0...1)
                .disabled(!global.sound)
                .accessibilityLabel("Volume")
        }
    }
}

/// Everything quick to change for one Mac, in one place: what's touched
/// most (sound, microphone) on top, then video, then what only a full
/// desktop has. Explanations show only when they say something.
struct MacControlsView: View {
    let connection: HostConnection
    /// The window they were opened from: a full desktop also shows its
    /// sizing and keyboard choices, and shortcuts are sent to it.
    var window: WeakKeyTarget = WeakKeyTarget(nil)
    private var forDesktop: Bool { window.target is DesktopWindowController }
    private var global: GlobalSharingState { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: connection.hostName).font(.headline).lineLimit(1)
                Text(verbatim: connection.routePath).font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                SoundRow(connection: connection)
                if !global.sound { turnedOff("Sound from other Macs is off.") { SoundSharing.isEnabled = true } }
                HStack(spacing: 8) {
                    Image(systemName: SoundSymbol.microphone(muted: !global.microphone || connection.microphoneMuted))
                        .frame(width: 22, alignment: .leading)
                        .foregroundStyle(.secondary)
                    Text("Share This Mac’s Microphone")
                    Spacer()
                    Toggle("Share This Mac’s Microphone", isOn: Binding(
                        get: { global.microphone && !connection.microphoneMuted },
                        set: { connection.setMicrophone(muted: !$0) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .disabled(!global.microphone)
                }
                if !global.microphone {
                    turnedOff("This Mac’s microphone is off for other Macs.") { MicrophoneSharing.isEnabled = true }
                }
            }
            if let viewer = connection.viewer, let target = viewer.settingsTarget(for: connection) {
                Divider()
                VideoQualitySection(target: target, model: viewer)
            }
            if let target = window.target {
                Divider()
                if forDesktop {
                    VStack(alignment: .leading, spacing: 8) {
                        SendShortcutMenu(target: target, forDesktop: true)
                        switchRow("Fit Desktop to Window", isOn: Binding(
                            get: { global.fitsWindow }, set: { DesktopPreferences.fitsWindow = $0 }))
                        switchRow("Send System Shortcuts to Desktop", isOn: Binding(
                            get: { global.capturesShortcuts }, set: { DesktopPreferences.capturesSystemShortcuts = $0 }))
                    }
                } else if let lock = RemoteShortcut.lockScreen {
                    // The one shortcut that means something without the other Mac's screen.
                    Button("Lock “\(connection.hostName)”") { lock.send(to: target) }
                }
            }
            Divider()
            // For every Mac: it shows what the video settings achieve.
            switchRow("Show Statistics", isOn: Binding(
                get: { global.statistics }, set: { StatisticsPreferences.isShown = $0 }))
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }

    private func switchRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }

    private func turnedOff(_ text: LocalizedStringKey, turnOn: @escaping () -> Void) -> some View {
        HStack {
            Text(text).explanation()
            Spacer()
            Button("Turn On", action: turnOn).controlSize(.small)
        }
    }
}

/// A full desktop's title bar: the speaker (sound at a glance, one click to
/// change it) and the rest of the controls.
struct DesktopTitlebarControls: View {
    let connection: HostConnection
    let window: WeakKeyTarget
    @State private var showsSound = false
    @State private var showsControls = false
    private var global: GlobalSharingState { .shared }

    var body: some View {
        HStack(spacing: 2) {
            // What other remote apps keep on their toolbar: the other Mac's
            // system shortcuts, one click away.
            if let target = window.target {
                SendShortcutMenu(target: target, forDesktop: true, compact: true)
            }
            Button { showsSound.toggle() } label: {
                Image(systemName: SoundSymbol.name(for: connection, sharing: global.sound))
                    .frame(width: 24, height: 18)
            }
            .help("Sound (⌃⌥⌘M mutes, ⌃⌥⌘↑ and ⌃⌥⌘↓ change the volume)")
            .popover(isPresented: $showsSound, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Sound from “\(connection.hostName)”").font(.headline)
                    SoundRow(connection: connection)
                    if !global.sound {
                        HStack {
                            Text("Sound from other Macs is off.").explanation()
                            Button("Turn On") { SoundSharing.isEnabled = true }.controlSize(.small)
                        }
                    }
                }
                .padding(14)
                .frame(width: 260, alignment: .leading)
            }
            Button { showsControls.toggle() } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 24, height: 18)
            }
            .help("Controls for this Mac (⌃⌥⌘C)")
            .popover(isPresented: $showsControls, arrowEdge: .bottom) {
                MacControlsView(connection: connection, window: window)
            }
        }
        .buttonStyle(.borderless)
    }
}

extension NSWindow {
    /// Puts the desktop's controls at the trailing end of the title bar.
    @MainActor
    func addDesktopControls(for desktop: DesktopWindowController) {
        let controls = DesktopTitlebarControls(connection: desktop.connection, window: WeakKeyTarget(desktop))
        let hosting = NSHostingView(rootView: controls.padding(.horizontal, 8))
        hosting.frame.size = NSSize(width: hosting.fittingSize.width, height: 28)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = hosting
        accessory.layoutAttribute = .trailing
        addTitlebarAccessoryViewController(accessory)
    }
}

/// A remote window, held weakly: the controls live in its own title bar.
struct WeakKeyTarget {
    weak var target: (any RemoteKeyTarget)?
    init(_ target: (any RemoteKeyTarget)?) { self.target = target }
}

/// The other Mac's system shortcuts, for the window the controls belong to.
struct SendShortcutMenu: View {
    let target: any RemoteKeyTarget
    let forDesktop: Bool
    /// A keyboard icon for a title bar, rather than a labelled button.
    var compact = false

    var body: some View {
        if compact {
            menu.labelStyle(.iconOnly)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 30)
                .help("Send a shortcut to the other Mac")
        } else {
            menu.fixedSize()
        }
    }

    private var menu: some View {
        Menu {
            ForEach(Array(RemoteShortcut.groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(group.filter { forDesktop || $0.forAppWindows }) { shortcut in
                    Button {
                        shortcut.send(to: target)
                    } label: {
                        Text(verbatim: "\(shortcut.title)    \(shortcut.glyphs)")
                    }
                }
            }
        } label: {
            Label("Send Shortcut", systemImage: "keyboard")
        }
    }
}

/// The controls opened with ⌃⌥⌘C, from the top right of the window in
/// front (app windows have no button of their own for them).
@MainActor
enum MacControlsPopover {
    private static var current: NSPopover?

    static func toggle(for connection: HostConnection, target: any RemoteKeyTarget, in window: NSWindow) {
        if let current, current.isShown {
            current.close()
            self.current = nil
            return
        }
        guard let view = window.contentView else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MacControlsView(connection: connection, window: WeakKeyTarget(target)))
        // Just below the top edge, near the right, pointing down into the window.
        let top = view.isFlipped ? view.bounds.minY + 1 : view.bounds.maxY - 1
        let anchor = NSRect(x: view.bounds.maxX - 48, y: top, width: 1, height: 1)
        popover.show(relativeTo: anchor, of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
        current = popover
    }
}

/// The menu bar panel's row for the selected Mac: sound and microphone at a
/// glance, and the rest of its controls one click away.
struct PanelQuickControls: View {
    let connection: HostConnection
    @State private var showsControls = false
    private var global: GlobalSharingState { .shared }

    var body: some View {
        HStack(spacing: 8) {
            SoundRow(connection: connection)
            Button {
                connection.setMicrophone(muted: !connection.microphoneMuted)
            } label: {
                Image(systemName: SoundSymbol.microphone(muted: !global.microphone || connection.microphoneMuted))
                    .frame(width: 20)
            }
            .buttonStyle(.borderless)
            .disabled(!global.microphone)
            .help(connection.microphoneMuted ? "Let “\(connection.hostName)” hear your microphone"
                                             : "Mute your microphone for “\(connection.hostName)”")
            Button { showsControls.toggle() } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 20)
            }
            .buttonStyle(.borderless)
            .help("Controls for this Mac")
            .popover(isPresented: $showsControls, arrowEdge: .trailing) {
                MacControlsView(connection: connection)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
    }
}

/// The Remote menu's volume slider, for the key remote window's Mac.
@MainActor
final class MenuVolumeSlider: NSView {
    let slider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)

    init(target: AnyObject, action: Selector) {
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
        let quiet = NSImageView(image: NSImage(systemSymbolName: "speaker.fill", accessibilityDescription: nil)!)
        let loud = NSImageView(image: NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: nil)!)
        for icon in [quiet, loud] { icon.contentTintColor = .secondaryLabelColor }
        slider.target = target
        slider.action = action
        slider.isContinuous = true
        slider.controlSize = .small
        slider.setAccessibilityLabel(String(localized: "Volume"))
        // Lined up with the menu items' titles; the slider takes the rest.
        let iconSize = NSSize(width: 18, height: 16)
        quiet.frame = NSRect(origin: NSPoint(x: 18, y: 5), size: iconSize)
        loud.frame = NSRect(origin: NSPoint(x: bounds.width - 14 - iconSize.width, y: 5), size: iconSize)
        loud.autoresizingMask = [.minXMargin]
        slider.frame = NSRect(x: quiet.frame.maxX + 6, y: 3, width: loud.frame.minX - 6 - quiet.frame.maxX - 6, height: 20)
        slider.autoresizingMask = [.width]
        for view in [quiet, slider, loud] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// A brief sign that a shortcut or menu item changed a Mac's sound or
/// microphone, as the Mac's own volume keys show one: without it, ⌃⌥⌘↑ in a
/// full-screen desktop changes something nobody can see. It hangs at the
/// top of the remote window, ignores the mouse, and fades after a moment.
@MainActor
enum ControlFeedback {
    private static var panel: NSPanel?
    private static var fade: DispatchWorkItem?

    /// `level` (0–1) draws a bar, as for the volume.
    static func show(symbol: String, text: String, level: Double? = nil, in window: NSWindow?) {
        guard let window else { return }
        let view = NSHostingView(rootView: FeedbackCapsule(symbol: symbol, text: text, level: level))
        let size = view.fittingSize
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = view
        let content = window.contentLayoutRect
        let frame = window.convertToScreen(content)
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 16,
                              width: size.width, height: size.height), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.alphaValue = 1
        panel.orderFront(nil)
        fade?.cancel()
        let work = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.3
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    guard panel.alphaValue == 0 else { return }
                    panel.parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                }
            })
        }
        fade = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient]
        return panel
    }
}

private struct FeedbackCapsule: View {
    let symbol: String
    let text: String
    let level: Double?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 22)
            if let level {
                ProgressView(value: level)
                    .progressViewStyle(.linear)
                    .frame(width: 120)
                    .accessibilityLabel(text)
            } else {
                Text(verbatim: text).font(.callout.weight(.medium))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
    }
}
