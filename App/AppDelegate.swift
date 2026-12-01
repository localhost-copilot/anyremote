import AnyRemoteDiagnostics
import AnyRemoteHost
import AnyRemoteWire
import AppKit
import OSLog
import SwiftUI

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "App")

/// Every AnyRemote instance is both a host (others may control this Mac)
/// and a viewer (this Mac controls others).
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let hostService = HostService()
    private lazy var tailnet = TailnetService(hostService: hostService)
    private lazy var viewer = ViewerModel(hostService: hostService, tailnet: tailnet)
    private lazy var hostSettings = HostSettingsModel(service: hostService)
    private let keyForwarder = KeyForwarder()
    private let remoteMenuBar = RemoteMenuBar()
    /// The Remote menu's connection line (host, latency, frame rate) and its separator.
    private let connectionItem = NSMenuItem()
    private let connectionSeparator = NSMenuItem.separator()
    /// The Remote menu's sound controls, for the key remote window's Mac.
    private lazy var volumeSlider = MenuVolumeSlider(target: self, action: #selector(changeVolume(_:)))
    private let volumeItem = NSMenuItem()
    private let soundSeparator = NSMenuItem.separator()
    private var muteItem: NSMenuItem?
    /// The rest of the key window's Mac's controls, hidden without one.
    private var macControlItems: [NSMenuItem] = []
    /// What only a full desktop has, shown while one is in front.
    private var desktopItems: [NSMenuItem] = []
    /// The other Mac's system shortcuts (`RemoteShortcut`).
    private let shortcutsMenu = NSMenu(title: String(localized: "Send Shortcut"))
    /// Caps offered in the Video Quality submenu, in Mbps (nil: automatic).
    private static let menuBitRates: [Int?] = [nil, 10, 20, 40, 80]
    private var hostsWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var updateWindow: NSWindow?
    private var diagnosticWindows: [NSWindow] = []
    private var statusMenu: StatusMenuController?
    private var dockProxies: DockProxies?
    private var pickerHotKey: GlobalHotKey?
    private var shortcutCapture: SystemShortcutCapture?
    private var inputSourceShortcuts: InputSourceShortcutRelay?
    private var isDevelopmentLaunch = false
    /// Development launches observe mirrors as they open.
    var developmentMirrorHandler: ((MirrorWindowController) -> Void)?
    var developmentDesktopHandler: ((DesktopWindowController) -> Void)?

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        AppLanguage.applyAtLaunch()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainThreadWatchdog.start()
        NSApp.mainMenu = makeMainMenu()
        PermissionGuide.cleanUpStaleEntries()
        let update = SoftwareUpdate.shared
        update.showWindow = { [weak self] in self?.showUpdateWindow() }
        update.activityDescription = { [weak self] in self?.relaunchConsequences() ?? [] }
        if update.isSupported { hostService.updateHandler = SoftwareUpdate.remoteRequestHandler() }
        update.start()
        hostService.onPairingRequest = { [weak self] prompt in
            guard let self else { return }
            PairingCodePanel.show(prompt, service: hostService)
        }
        hostService.onPairingEnded = { id, _ in PairingCodePanel.close(id: id) }
        if hostService.settingsStore.settings.isEnabled {
            do { try hostService.start() } catch {
                log.error("host failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
        tailnet.start()
        statusMenu = StatusMenuController(
            settings: hostSettings, viewer: viewer,
            actions: .init(showPicker: { [weak self] in self?.showHosts() },
                           showSettings: { [weak self] in self?.showSettings() }))
        hostSettings.onStatusChange = { [weak self] _ in self?.statusMenu?.updateIcon() }
        pickerHotKey = GlobalHotKey.pickerShortcut { [weak self] in self?.showHosts() }
        dockProxies = DockProxies(viewer: { [unowned self] in viewer })
        RemoteNotifications.shared.connection = { [unowned self] id in viewer.connections[id] }
        RemoteNotifications.shared.install()
        RemoteStatusItems.shared.connections = { [unowned self] in Array(viewer.connections.values) }
        keyForwarder.install(target: { NSApp.keyWindow?.windowController as? any RemoteKeyTarget })
        viewer.onOpenedMirror = { [weak self] mirror in
            mirror.onMenuBarChange = { [weak self] mirror in self?.updateRemoteMenus(for: mirror) }
            self?.developmentMirrorHandler?(mirror)
        }
        viewer.onOpenedDesktop = { [weak self] desktop in self?.developmentDesktopHandler?(desktop) }
        shortcutCapture = SystemShortcutCapture { NSApp.keyWindow?.windowController is DesktopWindowController }
        inputSourceShortcuts = InputSourceShortcutRelay { NSApp.keyWindow?.windowController is any RemoteKeyTarget }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                               queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            nonisolated(unsafe) let unsafeWindow = window
            MainActor.assumeIsolated {
                self?.updateRemoteMenus(for: unsafeWindow?.windowController as? MirrorWindowController)
            }
        }
        isDevelopmentLaunch = DevelopmentLaunch.run(arguments: ProcessInfo.processInfo.arguments, app: self)
        // Opened by a remote app's stand-in (from Spotlight or the Dock): its
        // window is all the person asked for.
        let openedForApp = UserDefaults.standard.bool(forKey: "AnyRemoteOpenedForApp")
        if !isDevelopmentLaunch, !openedForApp {
            showHosts()
            // A Mac that can't be controlled yet: show what's missing instead of
            // firing every system prompt at once.
            if hostService.settingsStore.settings.isEnabled, !HostService.permissions.allGranted { showSettings() }
        }
        if !openedForApp { NSApp.activate() }
    }

    /// The AnyRemote Dock icon always brings the main window back; remote
    /// apps have Dock icons of their own.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showHosts()
        return true
    }

    // Keep hosting when the last window closes: other Macs may rely on it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        shortcutCapture?.release()
        inputSourceShortcuts?.release()
        dockProxies?.quitAll()
        hostService.stop()
        SoftwareUpdate.shared.installOnQuit()
        // The sessions end asynchronously, too late for a quitting app.
        HostService.restoreDefaultInput()
    }

    var viewerModel: ViewerModel { viewer }
    var host: HostService { hostService }

    func showStatusPanel() { statusMenu?.showPanel() }
    var statusPanelFrame: NSRect? { statusMenu?.panelFrame }

    func keepDiagnosticWindow(_ window: NSWindow) { diagnosticWindows.append(window) }

    func installRemoteMenus(for mirror: MirrorWindowController) {
        if let mainMenu = NSApp.mainMenu { remoteMenuBar.install(for: mirror, in: mainMenu) }
    }

    private func updateRemoteMenus(for mirror: MirrorWindowController?) {
        guard let mainMenu = NSApp.mainMenu else { return }
        // Only the key mirror's menus are shown; other windows get ours back.
        if let mirror, NSApp.keyWindow?.windowController !== mirror { return }
        remoteMenuBar.install(for: mirror, in: mainMenu)
    }

    // MARK: Windows

    @objc func showHosts() {
        if hostsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "AnyRemote"
            window.toolbarStyle = .unified
            window.contentView = NSHostingView(rootView: HostsView(model: viewer))
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("AnyRemoteHosts")
            if window.frame.origin == .zero { window.center() }
            hostsWindow = window
        }
        NSApp.activate()
        hostsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = String(localized: "AnyRemote Settings")
            window.contentView = NSHostingView(rootView: HostSettingsView(model: hostSettings, tailnet: tailnet))
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func checkForUpdates(_ sender: Any?) {
        Task { await SoftwareUpdate.shared.check(userInitiated: true) }
    }

    private func showUpdateWindow() {
        if updateWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = String(localized: "Software Update")
            window.contentView = NSHostingView(rootView: UpdateView(update: .shared) { [weak window] in
                window?.close()
            })
            window.isReleasedWhenClosed = false
            window.center()
            updateWindow = window
        }
        // A background check shouldn't take the keyboard from another app.
        if NSApp.isActive {
            updateWindow?.makeKeyAndOrderFront(nil)
        } else {
            updateWindow?.orderFrontRegardless()
        }
    }

    /// What a relaunch now interrupts, for the update window.
    private func relaunchConsequences() -> [String] {
        var lines: [String] = []
        if let names = hostService.currentStatus.viewerName {
            lines.append(String(localized: "“\(names)” is controlling this Mac and is disconnected until AnyRemote is back."))
        }
        let open = viewer.connections.values.reduce(0) { $0 + $1.openMirrors.count + $1.openDesktops.count }
        if open > 0 {
            lines.append(String(localized: "Remote windows open here close; open them again afterwards."))
        }
        return lines
    }

    private var keyMirror: MirrorWindowController? {
        NSApp.keyWindow?.windowController as? MirrorWindowController
    }

    private var keyDesktop: DesktopWindowController? {
        NSApp.keyWindow?.windowController as? DesktopWindowController
    }

    /// One switch for every remote window and desktop.
    @objc private func toggleStatistics(_ sender: Any?) {
        StatisticsPreferences.isShown.toggle()
    }

    @objc private func closeMirror(_ sender: Any?) {
        keyMirror?.close()
        keyDesktop?.close()
    }

    /// The desktop of the display the key mirror's window is on, or of the
    /// Mac selected in the picker.
    @objc private func openFullDesktop(_ sender: Any?) {
        if let mirror = keyMirror {
            mirror.connection.openDesktop(displayID: mirror.connection.displayID(containing: mirror.stream.frame))
        } else if let connection = viewer.selectedConnection {
            connection.openDesktop()
        }
    }

    /// The remote window in front when the Remote menu opened. While one of
    /// its submenus is open, AppKit's menu window is the key window, yet the
    /// submenu's items are for that remote window.
    private weak var menuKeyTarget: (any RemoteKeyTarget)?

    /// The remote window (mirror or desktop) the Remote menu's controls act on.
    private var keyTarget: (any RemoteKeyTarget)? {
        guard let window = NSApp.keyWindow, window.level < .popUpMenu else { return menuKeyTarget }
        return window.windowController as? any RemoteKeyTarget
    }

    /// The Mac of the key remote window or desktop.
    private var keyConnection: HostConnection? {
        switch keyTarget {
        case let mirror as MirrorWindowController: mirror.connection
        case let desktop as DesktopWindowController: desktop.connection
        default: nil
        }
    }

    @objc private func toggleMute(_ sender: Any?) {
        guard let connection = keyConnection else { return }
        connection.setSound(muted: !connection.soundMuted)
        showSoundFeedback(connection)
    }

    /// The window the Remote menu's controls act on, for their feedback.
    private var keyTargetWindow: NSWindow? { (keyTarget as? NSWindowController)?.window }

    private func showSoundFeedback(_ connection: HostConnection) {
        let level = connection.soundMuted ? 0 : connection.soundVolume
        ControlFeedback.show(symbol: SoundSymbol.name(for: connection, sharing: SoundSharing.isEnabled),
                             text: connection.soundMuted ? String(localized: "Sound Muted") : String(localized: "Volume"),
                             level: level, in: keyTargetWindow)
    }

    /// The key window's Mac's controls, hanging from the window's top right.
    @objc private func showMacControls(_ sender: Any?) {
        guard let connection = keyConnection, let window = NSApp.keyWindow else { return }
        guard let target = keyTarget else { return }
        MacControlsPopover.toggle(for: connection, target: target, in: window)
    }

    /// One step of the Mac's own volume keys is 1/16; ten steps are easier
    /// to count, and slider positions stay round.
    private static let volumeStep = 0.1

    @objc private func turnVolumeUp(_ sender: Any?) { changeVolume(by: Self.volumeStep) }
    @objc private func turnVolumeDown(_ sender: Any?) { changeVolume(by: -Self.volumeStep) }

    private func changeVolume(by step: Double) {
        guard let connection = keyConnection else { return }
        // From a muted Mac, up starts from silence, as with the Mac's own keys.
        let current = connection.soundMuted ? 0 : connection.soundVolume
        connection.setSound(volume: ((current + step) * 10).rounded() / 10, muted: false)
        showSoundFeedback(connection)
    }

    @objc private func sendShortcut(_ sender: NSMenuItem) {
        guard let shortcut = (sender.representedObject as? RemoteShortcutBox)?.value,
              let target = keyTarget else { return }
        shortcut.send(to: target)
    }

    @objc private func toggleMicrophone(_ sender: Any?) {
        guard let connection = keyConnection else { return }
        connection.setMicrophone(muted: !connection.microphoneMuted)
        ControlFeedback.show(symbol: SoundSymbol.microphone(muted: connection.microphoneMuted),
                             text: connection.microphoneMuted ? String(localized: "Microphone Off")
                                                              : String(localized: "Microphone On"),
                             in: keyTargetWindow)
    }

    @objc private func chooseBitRate(_ sender: NSMenuItem) {
        guard let target = keyConnection.flatMap(viewer.settingsTarget(for:)) else { return }
        viewer.setMaximumBitRate(target, (sender.representedObject as? Int).map { $0 * 1_000_000 })
    }

    @objc private func chooseFrameRate(_ sender: NSMenuItem) {
        guard let target = keyConnection.flatMap(viewer.settingsTarget(for:)),
              let rate = sender.representedObject as? Int else { return }
        viewer.setFrameRate(target, rate)
    }

    @objc private func changeVolume(_ sender: NSSlider) {
        keyConnection?.setSound(volume: sender.doubleValue, muted: false)
    }

    @objc private func toggleFitDesktop(_ sender: Any?) { DesktopPreferences.fitsWindow.toggle() }
    @objc private func toggleCaptureShortcuts(_ sender: Any?) { DesktopPreferences.capturesSystemShortcuts.toggle() }

    /// The Remote menu shows how the key remote window's connection is doing.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === shortcutsMenu {
            // App windows show none of the other Mac's screen: only what matters without it.
            let desktop = keyTarget is DesktopWindowController
            for item in menu.items {
                if let shortcut = item.representedObject as? RemoteShortcutBox {
                    item.isHidden = !desktop && !shortcut.value.forAppWindows
                } else {
                    item.isHidden = !desktop // separators
                }
            }
            return
        }
        guard menu.items.contains(connectionItem) else { return }
        menuKeyTarget = NSApp.keyWindow?.windowController as? any RemoteKeyTarget
        let line: String?
        if let mirror = keyMirror {
            line = [mirror.connection.hostName, mirror.connection.routeLabel, mirror.connectionStatus.summary]
                .compactMap { $0 }.joined(separator: " · ")
        } else if let desktop = keyDesktop {
            line = [desktop.connection.hostName, desktop.connection.routeLabel, desktop.connectionStatus.summary]
                .compactMap { $0 }.joined(separator: " · ")
        } else {
            line = nil
        }
        connectionItem.title = line ?? ""
        connectionItem.isHidden = line == nil
        connectionSeparator.isHidden = line == nil
        let connection = keyConnection
        for item in [volumeItem, soundSeparator] + [muteItem].compactMap({ $0 }) + macControlItems {
            item.isHidden = connection == nil
        }
        for item in desktopItems { item.isHidden = !(keyTarget is DesktopWindowController) }
        if let connection {
            volumeSlider.slider.doubleValue = connection.soundMuted ? 0 : connection.soundVolume
            volumeSlider.slider.isEnabled = SoundSharing.isEnabled
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleFitDesktop(_:)):
            menuItem.state = DesktopPreferences.fitsWindow ? .on : .off
            return true
        case #selector(toggleCaptureShortcuts(_:)):
            menuItem.state = DesktopPreferences.capturesSystemShortcuts ? .on : .off
            return shortcutCapture?.isAvailable ?? false
        case #selector(openFullDesktop(_:)):
            return keyMirror != nil || viewer.selectedConnection?.state == .connected
        case #selector(toggleStatistics(_:)):
            menuItem.state = StatisticsPreferences.isShown ? .on : .off
            return true
        case #selector(toggleMute(_:)):
            menuItem.state = keyConnection?.soundMuted == true ? .on : .off
            return keyConnection != nil && SoundSharing.isEnabled
        case #selector(turnVolumeUp(_:)), #selector(turnVolumeDown(_:)):
            return keyConnection != nil && SoundSharing.isEnabled
        case #selector(sendShortcut(_:)):
            return keyConnection != nil
        case #selector(showMacControls(_:)):
            return keyConnection != nil
        case #selector(toggleMicrophone(_:)):
            menuItem.state = keyConnection?.microphoneMuted == true ? .on : .off
            return keyConnection != nil && MicrophoneSharing.isEnabled
        case #selector(chooseBitRate(_:)):
            guard let target = keyConnection.flatMap(viewer.settingsTarget(for:)) else { return false }
            let current = viewer.maximumBitRate(target).map { $0 / 1_000_000 }
            menuItem.state = (menuItem.representedObject as? Int) == current ? .on : .off
            return true
        case #selector(chooseFrameRate(_:)):
            guard let target = keyConnection.flatMap(viewer.settingsTarget(for:)) else { return false }
            let current = viewer.frameRate(target) ?? FrameRate.standard
            menuItem.state = (menuItem.representedObject as? Int) == current ? .on : .off
            return true
        case #selector(closeMirror(_:)):
            return keyMirror != nil || keyDesktop != nil
        case #selector(checkForUpdates(_:)):
            return SoftwareUpdate.shared.isSupported
        default:
            return true
        }
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let local: NSEvent.ModifierFlags = [.control, .option, .command]

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About AnyRemote"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(withTitle: String(localized: "Check for Updates…"), action: #selector(checkForUpdates(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide AnyRemote"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: String(localized: "Quit AnyRemote"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Text fields (pairing code, search) need the standard edit commands.
        // While a mirror is key, the key forwarder sends these keys to the host.
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        // Our controls. While a mirror is key every other shortcut goes to the
        // host, so these use ⌃⌥⌘.
        let remoteItem = NSMenuItem()
        let remoteMenu = NSMenu(title: RemoteMenuBar.ownMenuTitle)
        remoteMenu.delegate = self
        connectionItem.isEnabled = false
        remoteMenu.addItem(connectionItem)
        remoteMenu.addItem(connectionSeparator)
        @discardableResult
        func add(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
            let item = remoteMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = local
            return item
        }
        // Opening things, for any Mac.
        add(String(localized: "Open Remote Window…"), #selector(showHosts), "0")
        add(String(localized: "Open Full Desktop"), #selector(openFullDesktop(_:)), "d")
        // The Mac of the window in front: the same controls as its panel
        // (⌃⌥⌘C), here because app windows have no buttons of their own.
        remoteMenu.addItem(soundSeparator)
        let controls = add(String(localized: "Controls for This Mac…"), #selector(showMacControls(_:)), "c")
        muteItem = add(String(localized: "Mute Sound"), #selector(toggleMute(_:)), "m")
        volumeItem.view = volumeSlider
        remoteMenu.addItem(volumeItem)
        // The slider shows the volume; these only carry its keys. Arrow keys
        // as key equivalents are their function-key characters.
        for (title, action, key) in [
            (String(localized: "Turn Volume Up"), #selector(turnVolumeUp(_:)), NSUpArrowFunctionKey),
            (String(localized: "Turn Volume Down"), #selector(turnVolumeDown(_:)), NSDownArrowFunctionKey),
        ] {
            let item = add(title, action, String(Character(UnicodeScalar(key)!)))
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
        }
        // ⇧ with the sound's M: the other half of muting.
        let microphone = add(String(localized: "Mute Microphone"), #selector(toggleMicrophone(_:)), "m")
        microphone.keyEquivalentModifierMask = local.union(.shift)
        let quality = NSMenu(title: String(localized: "Video Quality"))
        for megabits in Self.menuBitRates {
            let title = megabits.map { String(localized: "Up to \($0) Mbps") } ?? String(localized: "Automatic")
            let item = quality.addItem(withTitle: title, action: #selector(chooseBitRate(_:)), keyEquivalent: "")
            item.representedObject = megabits
        }
        let qualityItem = remoteMenu.addItem(withTitle: String(localized: "Video Quality"), action: nil, keyEquivalent: "")
        qualityItem.submenu = quality
        let rates = NSMenu(title: String(localized: "Frame Rate"))
        for rate in FrameRate.supported {
            let item = rates.addItem(withTitle: "\(rate) Hz", action: #selector(chooseFrameRate(_:)), keyEquivalent: "")
            item.representedObject = rate
        }
        let ratesItem = remoteMenu.addItem(withTitle: String(localized: "Frame Rate"), action: nil, keyEquivalent: "")
        ratesItem.submenu = rates
        shortcutsMenu.delegate = self
        for (index, group) in RemoteShortcut.groups.enumerated() {
            if index > 0 { shortcutsMenu.addItem(.separator()) }
            for shortcut in group {
                let item = shortcutsMenu.addItem(withTitle: shortcut.title, action: #selector(sendShortcut(_:)), keyEquivalent: "")
                item.attributedTitle = shortcut.menuTitle
                item.representedObject = RemoteShortcutBox(shortcut)
            }
        }
        let shortcutsItem = remoteMenu.addItem(withTitle: String(localized: "Send Shortcut"), action: nil, keyEquivalent: "")
        shortcutsItem.submenu = shortcutsMenu
        macControlItems = [controls, microphone, qualityItem, ratesItem, shortcutsItem]
        // Only a full desktop has these; shown while one is in front, their
        // keys work anywhere, as before.
        let desktopSeparator = NSMenuItem.separator()
        remoteMenu.addItem(desktopSeparator)
        let fit = add(String(localized: "Fit Desktop to Window"), #selector(toggleFitDesktop(_:)), "r")
        let capture = add(String(localized: "Send System Shortcuts to Desktop"), #selector(toggleCaptureShortcuts(_:)), "k")
        for item in [fit, capture] { item.allowsKeyEquivalentWhenHidden = true }
        desktopItems = [desktopSeparator, fit, capture]
        remoteMenu.addItem(.separator())
        add(String(localized: "Show Statistics"), #selector(toggleStatistics(_:)), "i")
        add(String(localized: "Close on This Mac"), #selector(closeMirror(_:)), "w")
        remoteItem.submenu = remoteMenu
        main.addItem(remoteItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return main
    }
}
