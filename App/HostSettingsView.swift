import AnyRemoteHost
import AppKit
import ServiceManagement
import SwiftUI

/// Settings for letting other Macs control this one.
@MainActor
@Observable
final class HostSettingsModel {
    let service: HostService
    private(set) var settings: HostSettings
    private(set) var status: HostService.Status
    private(set) var permissions = HostService.permissions
    private(set) var herdrInstalled: Bool?
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    @ObservationIgnored var onStatusChange: ((HostService.Status) -> Void)?

    init(service: HostService) {
        self.service = service
        settings = service.settingsStore.settings
        status = service.currentStatus
        service.onStatusChange = { [weak self] status in
            self?.status = status
            self?.onStatusChange?(status)
        }
        service.onPairedViewersChange = { [weak self] in self?.reloadSettings() }
    }

    /// Takes changes made elsewhere: a Mac that paired, or a key offered to one.
    func reloadSettings() {
        let current = service.settingsStore.settings
        if current != settings { settings = current }
    }

    func refreshPermissions() {
        reloadSettings()
        let current = HostService.permissions
        if current != permissions { permissions = current }
        let driver = MicrophoneDriverInstaller.status
        if driver != microphoneDriver { microphoneDriver = driver }
        Task {
            let denied = await RemoteNotifications.isDenied()
            if denied != notificationsDenied { notificationsDenied = denied }
        }
    }

    func setEnabled(_ enabled: Bool) {
        service.settingsStore.update { $0.isEnabled = enabled }
        settings = service.settingsStore.settings
        if enabled {
            try? service.start()
        } else {
            service.stop()
        }
    }

    /// Revokes a paired Mac's key (nil: the legacy code) after asking.
    func confirmRemoval(of viewer: PairedViewer?) {
        let alert = NSAlert()
        if let viewer {
            alert.messageText = String(localized: "Remove “\(viewer.name)”?")
            alert.informativeText = String(localized: "It can no longer control this Mac until it pairs again. If it’s connected now, it’s disconnected.")
        } else {
            alert.messageText = String(localized: "Remove the old pairing code?")
            alert.informativeText = String(localized: "Macs paired with the 20-character code of earlier versions can no longer control this Mac until they pair again.")
        }
        alert.addButton(withTitle: String(localized: "Remove"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        service.revokeViewer(id: viewer?.id)
        reloadSettings()
    }

    func setVirtualDisplay(_ mode: HostSettings.VirtualDisplayMode) {
        service.settingsStore.update { $0.virtualDisplay = mode }
        settings = service.settingsStore.settings
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSAlert(error: error).runModal()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private(set) var language = AppLanguage.current

    private(set) var showsRemoteAppsInDock = DockProxies.isEnabled
    private(set) var sharesClipboard = ClipboardSharing.isEnabled
    private(set) var showsRemoteNotifications = RemoteNotifications.isEnabled
    private(set) var showsRemoteStatusItems = RemoteStatusItems.isEnabled
    /// Notifications are turned off for AnyRemote in System Settings.
    private(set) var notificationsDenied = false
    private(set) var playsRemoteSound = SoundSharing.isEnabled
    private(set) var sendsMicrophone = MicrophoneSharing.isEnabled
    private(set) var microphoneDriver = MicrophoneDriverInstaller.status
    private(set) var isChangingMicrophoneDriver = false

    func setSendsMicrophone(_ value: Bool) {
        sendsMicrophone = value
        MicrophoneSharing.isEnabled = value
    }

    func installMicrophoneDriver() {
        changeMicrophoneDriver { await MicrophoneDriverInstaller.install(service: $0) }
    }

    func removeMicrophoneDriver() {
        changeMicrophoneDriver { await MicrophoneDriverInstaller.remove(service: $0) }
    }

    private func changeMicrophoneDriver(_ change: @escaping (HostService) async -> Bool) {
        guard !isChangingMicrophoneDriver else { return }
        isChangingMicrophoneDriver = true
        Task {
            _ = await change(service)
            microphoneDriver = MicrophoneDriverInstaller.status
            isChangingMicrophoneDriver = false
        }
    }
    private(set) var composesOnThisMac = TextInputPreferences.composesOnThisMac

    func setComposesOnThisMac(_ value: Bool) {
        composesOnThisMac = value
        TextInputPreferences.composesOnThisMac = value
    }

    func setPlaysRemoteSound(_ value: Bool) {
        playsRemoteSound = value
        SoundSharing.isEnabled = value
    }

    func setMutesSoundWhileShared(_ value: Bool) {
        service.settingsStore.update { $0.mutesSoundWhileShared = value }
        settings = service.settingsStore.settings
        service.settingsChanged()
    }

    func setAllowsTerminalsAndAgents(_ value: Bool) {
        service.settingsStore.update { $0.allowsTerminalsAndAgents = value }
        settings = service.settingsStore.settings
        service.settingsChanged()
        Task { await refreshHerdrAvailability() }
    }

    func refreshHerdrAvailability() async {
        herdrInstalled = await service.isHerdrInstalled()
    }

    func setSharesClipboard(_ value: Bool) {
        sharesClipboard = value
        ClipboardSharing.isEnabled = value
    }

    func setShowsRemoteStatusItems(_ value: Bool) {
        showsRemoteStatusItems = value
        RemoteStatusItems.isEnabled = value
    }

    func setShowsRemoteNotifications(_ value: Bool) {
        showsRemoteNotifications = value
        RemoteNotifications.isEnabled = value
    }

    func setShowsRemoteAppsInDock(_ value: Bool) {
        showsRemoteAppsInDock = value
        DockProxies.isEnabled = value
    }

    func setLanguage(_ language: AppLanguage) {
        guard language != self.language else { return }
        AppLanguage.choose(language)
        self.language = language
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart AnyRemote to change the language?")
        alert.informativeText = String(localized: "The new language is used the next time AnyRemote opens. Open remote windows will close.")
        alert.addButton(withTitle: String(localized: "Restart Now"))
        alert.addButton(withTitle: String(localized: "Later"))
        if alert.runModal() == .alertFirstButtonReturn { Self.relaunch() }
    }

    /// Screen Recording only takes effect in a new process.
    static func relaunch() {
        // A shell outlives us and opens a fresh copy once this one has quit.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.8; /usr/bin/open -n \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

struct HostSettingsView: View {
    @Bindable var model: HostSettingsModel
    let tailnet: TailnetService

    var body: some View {
        Form {
            sharingSection
            if model.settings.isEnabled { permissionsSection }
            if model.settings.isEnabled { pairingSection }
            if model.settings.isEnabled { herdrSection }
            TailscaleSettingsSection(tailnet: tailnet)
            Section("Display") {
                Toggle(isOn: Binding(
                    get: { model.settings.virtualDisplay != .never },
                    set: { model.setVirtualDisplay($0 ? .automatic : .never) })) {
                    Text("Match the Controlling Device’s Screens")
                    Text(model.settings.virtualDisplay == .never
                     ? "Remotely controlled windows stay on this Mac's screens and can be no larger than them. When one goes full screen, your other windows move aside."
                     : "Remotely controlled windows move to virtual displays that match the controlling device’s screens. They can go full screen without moving your other windows, and they move back when the device disconnects.")
                }
            }
            Section("Sound") {
                Toggle("Play Sound from Other Macs", isOn: Binding(
                    get: { model.playsRemoteSound }, set: { model.setPlaysRemoteSound($0) }))
                Text("You hear the apps whose windows are open here, or everything while a full desktop is open.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Mute This Mac While Its Sound Plays Elsewhere", isOn: Binding(
                    get: { model.settings.mutesSoundWhileShared }, set: { model.setMutesSoundWhileShared($0) }))
                Text("When another device controls this Mac, the apps it listens to go quiet here.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            microphoneSection
            Section("Typing") {
                Picker("Input Method", selection: Binding(
                    get: { model.composesOnThisMac }, set: { model.setComposesOnThisMac($0) })) {
                    Text("This Mac's").tag(true)
                    Text("The Other Mac's").tag(false)
                }
                Text(model.composesOnThisMac
                     ? "Type with this Mac's input method; its candidates show next to the other Mac's text."
                     : "The other Mac's input method composes. It switches along with the input source you select here, if that Mac has it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("General") {
                Picker("Language", selection: Binding(get: { model.language }, set: { model.setLanguage($0) })) {
                    Text(verbatim: "English").tag(AppLanguage.english)
                    Text(verbatim: "简体中文").tag(AppLanguage.simplifiedChinese)
                    Text("Follow System").tag(AppLanguage.system)
                }
                Toggle("Share Clipboard", isOn: Binding(
                    get: { model.sharesClipboard }, set: { model.setSharesClipboard($0) }))
                Text("Copy on one Mac, paste on the other: text, images and links. Files and passwords stay on their Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Show Remote Apps in the Dock", isOn: Binding(
                    get: { model.showsRemoteAppsInDock }, set: { model.setShowsRemoteAppsInDock($0) }))
                Text("Each app with windows open here gets its own Dock icon and ⌘Tab entry, with its badge. Quitting it closes its windows on this Mac only. It stays in Applications › AnyRemote, so Spotlight finds it and its icon can be kept in the Dock.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Show Other Macs’ Menu Bar Items", isOn: Binding(
                    get: { model.showsRemoteStatusItems }, set: { model.setShowsRemoteStatusItems($0) }))
                Text("While a Mac has windows open here, its icon in the menu bar lists the items on the right of its menu bar: choose one to use its menu or panel here.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Show Notifications from Other Macs", isOn: Binding(
                    get: { model.showsRemoteNotifications }, set: { model.setShowsRemoteNotifications($0) }))
                Text("Notifications of apps on a connected Mac appear here too. Clicking one opens it on that Mac and brings its window here.")
                    .font(.callout).foregroundStyle(.secondary)
                if model.showsRemoteNotifications, model.notificationsDenied {
                    HStack {
                        Label("Notifications are turned off for AnyRemote in System Settings.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button("Open Notification Settings…") { RemoteNotifications.openSystemSettings() }
                    }
                }
                Toggle("Open AnyRemote at Login", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Text("Recommended on a Mac mini that is controlled remotely, so it’s ready after a restart.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            UpdateSettingsSection(update: .shared)
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .frame(minHeight: 560)
        .onAppear { model.refreshPermissions() }
        .task { await model.refreshHerdrAvailability() }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in model.refreshPermissions() }
    }

    // MARK: Sections

    private var herdrSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { model.settings.allowsTerminalsAndAgents },
                set: { model.setAllowsTerminalsAndAgents($0) })) {
                Text("Allow Terminals and Agents")
                Text("Paired devices can see and use the terminals and coding agents running in herdr on this Mac, and run commands as you.")
            }
            if model.herdrInstalled == false {
                LabeledContent {
                    Link("herdr.dev", destination: URL(string: "https://herdr.dev")!)
                } label: {
                    Text("herdr isn’t installed on this Mac")
                }
                .font(.callout)
            }
        }
    }

    private var microphoneSection: some View {
        Section("Microphone") {
            Toggle("Use This Mac’s Microphone on Other Macs", isOn: Binding(
                get: { model.sendsMicrophone }, set: { model.setSendsMicrophone($0) }))
            Text("When an app on the Mac you control records — a call, a voice message, dictation — it hears this Mac’s microphone. The microphone is on only while that app records.")
                .font(.callout).foregroundStyle(.secondary)
            LabeledContent {
                switch model.microphoneDriver {
                case .notInstalled:
                    Button("Install…") { model.installMicrophoneDriver() }
                        .disabled(model.isChangingMicrophoneDriver)
                case .outdated:
                    Button("Update…") { model.installMicrophoneDriver() }
                        .disabled(model.isChangingMicrophoneDriver)
                case .installed:
                    Button("Remove…") { model.removeMicrophoneDriver() }
                        .disabled(model.isChangingMicrophoneDriver)
                }
            } label: {
                Text("AnyRemote Microphone")
                Text(model.microphoneDriver == .notInstalled ? "Not installed" : "Installed")
            }
            Text("So that apps on this Mac can hear the Mac that controls it, AnyRemote adds a microphone here and makes it the default input while that Mac is connected. Installing it needs an administrator password, and this Mac’s sound pauses for a moment.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var sharingSection: some View {
        Section {
            Toggle(isOn: Binding(get: { model.settings.isEnabled }, set: { model.setEnabled($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow Other Devices to Control This Mac").font(.headline)
                    Text(statusText).font(.callout).foregroundStyle(statusColor)
                }
            }
            .toggleStyle(.switch)
            ForEach(model.status.viewers) { viewer in
                HStack {
                    Label("“\(viewer.name)” is controlling this Mac", systemImage: "person.crop.circle.badge.checkmark")
                    Spacer()
                    Button("Disconnect") { model.service.disconnectViewer(id: viewer.id) }
                }
            }
        }
    }

    private var permissionsSection: some View {
        Section {
            permissionRow("Screen Recording", detail: "Lets the controlling device see window contents", permission: .screenRecording)
            permissionRow("Accessibility", detail: "Lets the controlling device click, type, resize windows and use menus",
                          permission: .accessibility)
        } header: {
            HStack {
                Text("Permissions")
                Spacer()
                if model.permissions.allGranted {
                    Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                }
            }
        }
    }

    /// The Macs that may control this one, each with its own key.
    private var pairingSection: some View {
        Section {
            ForEach(model.settings.viewers) { viewer in
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: viewer.name)
                            Text("Paired \(viewer.created.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "link")
                    }
                    Spacer()
                    Button("Remove…") { model.confirmRemoval(of: viewer) }
                }
            }
            if model.settings.legacyCode != nil {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Macs paired with the old code")
                            Text("The 20-character code of AnyRemote before 0.31")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "key")
                    }
                    Spacer()
                    Button("Remove…") { model.confirmRemoval(of: nil) }
                }
            }
            if model.settings.viewers.isEmpty, model.settings.legacyCode == nil {
                Text("No devices are paired with this Mac yet.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Paired Devices")
        } footer: {
            Text("To pair a device, choose this Mac in AnyRemote for Mac or Android. This Mac shows a six-digit code to enter on that device.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    private var statusText: String {
        if !model.settings.isEnabled { return String(localized: "Off: other devices can’t connect to this Mac") }
        if let error = model.status.error { return String(localized: "Error: \(error)") }
        if model.status.viewerName != nil { return String(localized: "Being controlled") }
        if !model.permissions.allGranted { return String(localized: "Some permissions are missing. Remote control may be limited.") }
        if model.status.isListening { return String(localized: "Ready, waiting for a connection (port \(String(model.status.port ?? 0)))") }
        return String(localized: "Starting…")
    }

    private var statusColor: Color {
        if !model.settings.isEnabled { return .secondary }
        if model.status.error != nil || !model.permissions.allGranted { return .orange }
        return .green
    }

    private func permissionRow(_ title: LocalizedStringKey, detail: LocalizedStringKey,
                               permission: PermissionGuide.Permission) -> some View {
        let granted = permission.isGranted(model.permissions)
        let isNext = PermissionGuide.Permission.allCases.first { !$0.isGranted(model.permissions) } == permission
        return HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("On").foregroundStyle(.secondary)
            } else if isNext {
                Button("Turn On…") { PermissionGuide.shared.start(permission) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Turn On…") { PermissionGuide.shared.start(permission) }
            }
        }
    }
}

/// Settings › Tailscale: the embedded node, its sign-in and this Mac on the tailnet.
private struct TailscaleSettingsSection: View {
    let tailnet: TailnetService

    var body: some View {
        Section("Tailscale") {
            Toggle(isOn: Binding(get: { tailnet.isEnabled }, set: { tailnet.setEnabled($0) })) {
                Text("Connect Through Tailscale")
                Text("AnyRemote joins your tailnet as its own device. Other devices on the tailnet can reach this Mac without running the Tailscale app here.")
            }
            if tailnet.isEnabled { state }
        }
    }

    @ViewBuilder
    private var state: some View {
        switch tailnet.phase {
        case .off:
            EmptyView()
        case .systemTailscale:
            Label("The Tailscale app is connected on this Mac, and AnyRemote uses it.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
        case .starting:
            HStack {
                ProgressView().controlSize(.small)
                Text("Starting…").foregroundStyle(.secondary)
            }
        case .needsLogin:
            HStack {
                Text("Sign in to Tailscale in your browser to add this Mac to your tailnet.")
                Spacer()
                Button("Sign In…") { tailnet.signIn() }.buttonStyle(.borderedProminent)
            }
        case .needsApproval:
            Label("Signed in. The tailnet’s admin has to approve this Mac in the Tailscale admin console.",
                  systemImage: "hourglass")
        case .running:
            running
        case .failed(let message):
            Label("Couldn’t start Tailscale: \(message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var running: some View {
        if let user = tailnet.status?.user {
            LabeledContent("Signed In As") { Text(verbatim: user) }
        }
        if let device = tailnet.status?.device {
            LabeledContent("This Mac") {
                Text(verbatim: [device.name, device.preferredAddress].compactMap { $0 }.joined(separator: " · "))
                    .textSelection(.enabled)
            }
            if let expiry = device.keyExpiry {
                let soon = expiry.timeIntervalSinceNow < 14 * 24 * 3600
                Text("Its key expires on \(expiry.formatted(date: .abbreviated, time: .omitted)). Turn off key expiry for this device in the Tailscale admin console, so other devices can still reach it after that.")
                    .font(.callout).foregroundStyle(soon ? .orange : .secondary)
            }
        }
        HStack {
            Text(tailnet.anyRemoteMacs.isEmpty
                 ? String(localized: "No other Mac on the tailnet runs AnyRemote yet.")
                 : String(localized: "Macs on the tailnet running AnyRemote: \(ListFormatter.localizedString(byJoining: tailnet.anyRemoteMacs.map(\.name)))"))
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Sign Out") { tailnet.signOut() }
        }
    }
}

/// Settings › Updates.
private struct UpdateSettingsSection: View {
    @Bindable var update: SoftwareUpdate

    var body: some View {
        Section("Updates") {
            if update.isSupported {
                Toggle("Check for Updates Automatically", isOn: $update.automaticallyChecks)
                Text("New versions download in the background and install when you choose, or when AnyRemote quits. Other Macs you control can be updated from this one.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("AnyRemote \(update.currentVersion)")
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if case .ready = update.state {
                    Button("Install and Relaunch…") { Task { await update.check(userInitiated: true) } }
                } else if update.isSupported {
                    Button("Check Now") { Task { await update.check(userInitiated: true) } }
                        .disabled(isBusy)
                }
            }
        }
    }

    private var isBusy: Bool {
        switch update.state {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    private var status: String {
        guard update.isSupported else {
            return String(localized: "This build isn’t signed for updates (a development build).")
        }
        switch update.state {
        case .idle:
            return update.lastChecked.map { String(localized: "Last checked \($0.formatted(.relative(presentation: .named)))") }
                ?? String(localized: "Not checked yet")
        case .checking: return String(localized: "Checking…")
        case .upToDate: return String(localized: "Up to date")
        case .downloading(let version, _): return String(localized: "Downloading \(version)…")
        case .ready(let staged): return String(localized: "\(staged.manifest.version) is ready to install")
        case .installing(let version): return String(localized: "Installing \(version)…")
        case .failed(let message): return message
        }
    }
}
