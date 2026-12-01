import AnyRemoteClient
import AnyRemoteMedia
import AnyRemoteNetwork
import AnyRemoteWindowControl
import AnyRemoteWire
import AppKit
import Network
import OSLog

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "Connection")

/// A host the viewer can connect to: this Mac, a Bonjour result, or a saved address.
struct HostTarget: Hashable, Identifiable, Sendable {
    enum Kind: Hashable, Sendable {
        case thisMac
        case discovered
        case saved
        /// Paired over Bonjour and not advertised right now.
        case offline
        /// On the tailnet: a paired Mac that isn't on this network, or one
        /// running AnyRemote that the embedded node found there.
        case tailnet
    }

    var id: String
    var name: String
    var kind: Kind
    var endpoint: NWEndpoint
    var hostID: String?
    var savedID: String?
    /// Reached through the embedded tailnet node rather than this Mac's
    /// own network (which carries the tailnet when the Tailscale app runs).
    var viaTailnetNode = false

    static func endpoint(fromAddress address: String) -> NWEndpoint? {
        var host = address.trimmingCharacters(in: .whitespaces)
        var port = AnyRemoteService.defaultPort
        // "host:port", "[ipv6]:port"; a bare IPv6 address has several colons.
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]"),
           host.hasPrefix("[") || host.filter({ $0 == ":" }).count == 1 {
            guard let parsed = UInt16(host[host.index(after: colon)...]) else { return nil }
            port = parsed
            host = String(host[..<colon])
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }
}

/// One live connection to a host and the windows opened from it.
@MainActor
@Observable
final class HostConnection {
    enum State: Equatable {
        case connecting
        case connected
        case failed(String)
        case disconnected
    }

    let target: HostTarget
    private(set) var state: State = .connecting
    /// The connection failed because the two Macs speak different protocols.
    /// `host` is the other Mac's AnyRemote; nil when it's from before
    /// protocol 20 and doesn't say.
    private(set) var versionMismatch: VersionMismatch?
    struct VersionMismatch { var host: AppVersionInfo? }
    private(set) var welcome: HostWelcome?
    private(set) var listing: WindowListing?
    /// The host's apps, loaded when the picker shows them.
    private(set) var applications: ApplicationListing?
    // Images come after the lists they belong to, over the transfer
    // connection (see `RemoteHostClient.fetchImages`).
    /// App icons by path. Kept while connected, so each is fetched once,
    /// when a tile first shows it (`needIcon`).
    private(set) var applicationIcons: [String: Data] = [:]
    /// Icons of the listed windows' apps, by bundle identifier; kept likewise.
    private(set) var windowIcons: [String: Data] = [:]
    /// The latest thumbnail of each listed window.
    private(set) var thumbnails: [UInt32: Data] = [:]
    /// App icons asked for, or about to be.
    @ObservationIgnored private var requestedIcons: Set<String> = []
    @ObservationIgnored private var iconBatch: [String] = []
    @ObservationIgnored private var launchRequested: Date?
    @ObservationIgnored var onLaunchedWindow: (() -> Void)?
    private(set) var isRefreshing = false
    /// Host windows currently mirrored here.
    private(set) var openWindowIDs: Set<UInt32> = []
    /// Host permissions missing as of the latest welcome or listing.
    private(set) var missingPermissions: [String] = []
    @ObservationIgnored let client: RemoteHostClient
    @ObservationIgnored private var mirrors: [UInt16: MirrorWindowController] = [:]
    /// Full desktops (whole host displays) shown here, by stream.
    @ObservationIgnored private var desktops: [UInt16: DesktopWindowController] = [:]
    /// Host displays currently shown as full desktops.
    private(set) var openDisplayIDs: Set<UInt32> = []
    @ObservationIgnored private var children: [UInt16: ChildWindowController] = [:]
    /// What the other Mac's menu bar items opened, shown below their icon.
    @ObservationIgnored private var popups: [UInt16: PopupWindowController] = [:]
    @ObservationIgnored private var pendingOpen: Set<UInt32> = []
    @ObservationIgnored private var cursorImages: [UInt32: NSCursor] = [:]
    @ObservationIgnored private(set) var currentCursor: NSCursor?
    @ObservationIgnored var onOpenedMirror: ((MirrorWindowController) -> Void)?
    @ObservationIgnored var onOpenedDesktop: ((DesktopWindowController) -> Void)?
    @ObservationIgnored var onClosed: (() -> Void)?
    @ObservationIgnored private var clipboard: SharedClipboard.Peer?
    @ObservationIgnored private var sharingObserver: NSObjectProtocol?
    @ObservationIgnored private var soundObserver: NSObjectProtocol?
    @ObservationIgnored private var microphoneObserver: NSObjectProtocol?
    @ObservationIgnored private var noticeObservers: [NSObjectProtocol] = []
    /// The Dock badges of the host's apps, for their Dock icons here.
    @ObservationIgnored private(set) var badges: [HostBadge] = []
    /// How loud this Mac's sound plays here, 0–1, whether it's muted, and
    /// whether it may hear this Mac's microphone: set from its controls,
    /// saved for that Mac (`onPreferencesChange`).
    private(set) var soundVolume = 1.0
    private(set) var soundMuted = false
    private(set) var microphoneMuted = false
    @ObservationIgnored var onPreferencesChange: ((HostConnection) -> Void)?
    /// For the settings kept with the paired Mac (video quality, frame rate).
    @ObservationIgnored weak var viewer: ViewerModel?
    @ObservationIgnored private var audioReportTimer: Timer?
    /// Sound statistics of the last second, while the host's sound plays here.
    @ObservationIgnored private(set) var audioReport: AudioStreamReceiver.Report?

    init(target: HostTarget, route: HostRoute, credential: PairingCredential) {
        self.target = target
        let videoCapabilities: VideoCapabilities?
        #if DEBUG
        if ProcessInfo.processInfo.environment["ANYREMOTE_HEVC_MAIN"] == "1" {
            videoCapabilities = VideoCapabilities(supportsHEVC444: false, supportsHEVCAlpha: false)
        } else {
            videoCapabilities = nil
        }
        #else
        videoCapabilities = nil
        #endif
        client = RemoteHostClient(route: route, credential: credential, viewerName: ComputerNameProvider.name,
                                  videoCapabilities: videoCapabilities)
        // The host's virtual display for remote windows takes this size, so
        // they can grow as large as this screen and fill it in full screen.
        // The screen being worked on (its key window: where Connect was
        // clicked), which needn't be the largest or the one with the menu
        // bar: with a 4K screen in use, the largest was a portrait one.
        client.screen = (NSScreen.main ?? NSScreen.screens.first)?.viewerScreen
        client.onEvent = { [weak self] event in self?.handle(event) }
        // The host fetches files of drags offered to it.
        let owner = WeakConnection(self)
        client.dragResolver = { dragID, itemID, reply in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let connection = owner.value else { return reply(nil) }
                    RemoteDragCoordinator.shared.resolve(connection: connection, dragID: dragID, itemID: itemID,
                                                         reply: reply)
                }
            }
        }
    }

    /// The name the user gave this Mac here (sidebar › Rename), which wins
    /// over the name the Mac reports, so every title and alert matches the
    /// sidebar. Set by `ViewerModel` once connected and on each rename.
    var savedName: String?

    var hostName: String { savedName ?? welcome?.hostName ?? target.name }

    // MARK: Which way the connection goes

    /// The tailnet node's view of the peer, for a connection through it.
    @ObservationIgnored weak var tailnet: TailnetService?

    /// Goes over the tailnet: through the embedded node, or to a tailnet
    /// address the Tailscale app routes.
    var isTailnet: Bool {
        client.route.isTailnet || client.connectedHost.map(TailnetAddress.isTailnet) == true
    }

    /// How the embedded node reaches the peer right now; nil through the
    /// Tailscale app (which doesn't say) and on the LAN. A path often
    /// starts relayed and turns direct within seconds.
    var tailnetPath: TailnetStatus.Path? {
        guard case let .tailnet(_, host, _) = client.route else { return nil }
        return tailnet?.peer(at: host)?.path
    }

    /// Relayed through a DERP server: higher latency, little bandwidth.
    var isRelayed: Bool { tailnetPath == .derp }

    /// For status lines next to "Connected": nil on the LAN, the usual case.
    var routeLabel: String? {
        guard state == .connected, isTailnet else { return nil }
        return isRelayed ? String(localized: "Tailscale relay") : String(localized: "Tailscale")
    }

    /// Which way, for the info sheet: "Local network", "Tailscale, direct"…
    var routePath: String {
        guard isTailnet else { return String(localized: "Local network") }
        switch tailnetPath {
        case .direct?: return String(localized: "Tailscale, direct")
        case .peerRelay?: return String(localized: "Tailscale, peer relay")
        case .derp?:
            var region: String?
            if case let .tailnet(_, host, _) = client.route { region = tailnet?.peer(at: host)?.relay }
            return region.map { String(localized: "Tailscale relay (\($0))") } ?? String(localized: "Tailscale relay")
        default: return String(localized: "Tailscale")
        }
    }

    /// For the statistics panel: the whole story.
    var routeDescription: String {
        guard isTailnet else { return routePath }
        let way = client.route.isTailnet ? String(localized: "built-in node") : String(localized: "Tailscale app")
        return "\(routePath) · \(way)"
    }

    /// The other Mac's AnyRemote, once it said: in the welcome, or when it
    /// refused another protocol.
    var hostVersion: AppVersionInfo? { welcome?.version ?? versionMismatch?.host }
    var openMirrors: [MirrorWindowController] { Array(mirrors.values) }
    var openDesktops: [DesktopWindowController] { Array(desktops.values) }

    /// The host's displays, main display first.
    var displays: [DisplaySummary] {
        let displays = listing?.displays ?? welcome?.displays ?? []
        return displays.sorted { ($0.isMain ?? false) && !($1.isMain ?? false) }
    }

    /// Shows a whole host display here (the main one by default). One that
    /// is already open is brought forward.
    func openDesktop(displayID: UInt32? = nil) {
        guard let displayID = displayID ?? displays.first?.displayID else { return }
        if let existing = desktops.values.first(where: { $0.displayID == displayID }) {
            NSApp.activate()
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        client.openDisplay(displayID)
    }

    /// The host display a mirrored window is on.
    func displayID(containing frame: CGRect) -> UInt32? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return (displays.first { $0.frame.contains(center) } ?? displays.first { $0.frame.intersects(frame) })?.displayID
    }

    /// Closes the mirror only; the window stays open on the host.
    func closeMirror(windowID: UInt32) {
        mirrors.values.first { $0.windowID == windowID }?.close()
    }

    // MARK: Sound

    /// Whether this Mac's sound plays here: sound from other Macs is on
    /// (Settings) and this one isn't muted. A muted Mac stops sending it,
    /// so it plays on that Mac again unless muted there.
    var playsSound: Bool { SoundSharing.isEnabled && !soundMuted }

    func setSound(volume: Double? = nil, muted: Bool? = nil) {
        let volume = min(max(volume ?? soundVolume, 0), 1)
        let muted = muted ?? soundMuted
        guard volume != soundVolume || muted != soundMuted else { return }
        let mutedChanged = muted != soundMuted
        soundVolume = volume
        soundMuted = muted
        // The volume applies here; only muting is the host's business.
        client.setAudioVolume(volume)
        if mutedChanged { client.setAudio(enabled: playsSound) }
        onPreferencesChange?(self)
    }

    /// Whether this Mac may hear this one's microphone: on in Settings and
    /// not muted for this Mac.
    var sendsMicrophone: Bool { MicrophoneSharing.isEnabled && !microphoneMuted }

    func setMicrophone(muted: Bool) {
        guard muted != microphoneMuted else { return }
        microphoneMuted = muted
        client.setMicrophone(enabled: sendsMicrophone)
        onPreferencesChange?(self)
    }

    private func updateSound() {
        client.setAudioVolume(soundVolume)
        client.setAudio(enabled: playsSound)
    }

    func connect(takeOver: Bool = false) async throws {
        state = .connecting
        // Sent as soon as the host has let us in.
        updateSound()
        client.setMicrophone(enabled: sendsMicrophone)
        updateNotices()
        do {
            welcome = try await client.connect(takeOver: takeOver)
            missingPermissions = welcome?.missingPermissions ?? []
            state = .connected
            updateClipboardSharing()
            sharingObserver = NotificationCenter.default.addObserver(
                forName: ClipboardSharing.changed, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateClipboardSharing() }
            }
            soundObserver = NotificationCenter.default.addObserver(
                forName: SoundSharing.changed, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSound() }
            }
            microphoneObserver = NotificationCenter.default.addObserver(
                forName: MicrophoneSharing.changed, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.client.setMicrophone(enabled: self.sendsMicrophone) }
            }
            // Badges only show on the remote apps' Dock icons, so they follow that setting.
            noticeObservers = [RemoteNotifications.changed, .mirrorsChanged].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateNotices() }
                }
            }
            sendTextInput()
            textInputObserver = NotificationCenter.default.addObserver(
                forName: TextInputPreferences.changed, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendTextInput() }
            }
            startAudioReports()
            await refresh()
        } catch {
            if case .incompatible(let host)? = error as? ConnectionError { versionMismatch = VersionMismatch(host: host) }
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    @ObservationIgnored private var textInputObserver: NSObjectProtocol?
    @ObservationIgnored private var sentTextInput: TextInputSettings?

    /// Whose input method composes.
    private func sendTextInput() {
        guard state == .connected else { return }
        let settings = TextInputSettings(composesOnViewer: TextInputPreferences.composesOnThisMac)
        guard settings != sentTextInput else { return }
        sentTextInput = settings
        client.send(.textInput(settings))
    }

    private func updateNotices() {
        client.setNotices(NoticeSubscription(notifications: RemoteNotifications.isEnabled,
                                             badges: DockProxies.isEnabled))
    }

    /// Starts or stops sharing the clipboard with the host, per the setting.
    private func updateClipboardSharing() {
        let enabled = ClipboardSharing.isEnabled && state == .connected
        guard enabled != (clipboard != nil) else { return }
        clipboard?.leave()
        clipboard = nil
        client.setClipboard(nil)
        // Ahead of this side's first offer, on the same queue.
        client.send(.pasteboardSharing(enabled: enabled))
        guard enabled else { return }
        let client = client
        // What was copied here before connecting can be pasted there right away.
        let peer = SharedClipboard.shared.join(
            sendingCurrent: true,
            prefetch: isTailnet ? .internet : .localNetwork,
            send: { client.send(.pasteboardOffer($0)) },
            fetch: { client.fetchPasteboard(offerID: $0, item: $1, type: $2, completion: $3) })
        client.setClipboard(.init(receive: { peer.receive($0) },
                                  provide: { peer.provide(offerID: $0, item: $1, type: $2, reply: $3) }))
        clipboard = peer
    }

    private func stopClipboardSharing() {
        clipboard?.leave()
        clipboard = nil
        client.setClipboard(nil)
        if let sharingObserver { NotificationCenter.default.removeObserver(sharingObserver) }
        sharingObserver = nil
        if let soundObserver { NotificationCenter.default.removeObserver(soundObserver) }
        soundObserver = nil
        if let microphoneObserver { NotificationCenter.default.removeObserver(microphoneObserver) }
        microphoneObserver = nil
        noticeObservers.forEach { NotificationCenter.default.removeObserver($0) }
        noticeObservers = []
        if !badges.isEmpty {
            badges = []
            NotificationCenter.default.post(name: .mirrorsChanged, object: nil)
        }
        if let textInputObserver { NotificationCenter.default.removeObserver(textInputObserver) }
        textInputObserver = nil
        sentTextInput = nil
        audioReportTimer?.invalidate()
        audioReportTimer = nil
        audioReport = nil
    }

    private func startAudioReports() {
        let printsStatistics = ProcessInfo.processInfo.environment["ANYREMOTE_STATS_STDOUT"] == "1"
        audioReportTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.audioReport = self.client.takeAudioReport()
                if printsStatistics, let report = self.audioReport { print(report.description) }
            }
        }
    }

    func disconnect() {
        stopClipboardSharing()
        for mirror in mirrors.values { mirror.close() }
        for desktop in desktops.values { desktop.close() }
        client.disconnect()
        state = .disconnected
    }

    /// The host's apps minus AnyRemote itself and the Dock stand-ins it makes
    /// for remote apps: opening those here would only mirror AnyRemote.
    var offeredApplications: [HostApplication] {
        (applications?.applications ?? []).filter {
            !($0.bundleIdentifier ?? "").hasPrefix("com.localhost-copilot.anyremote")
        }
    }

    func loadApplications() async {
        for attempt in 1...2 {
            guard state == .connected else { return }
            do {
                applications = try await client.listApplications()
                return
            } catch ConnectionError.timedOut where attempt == 1 {
                // A slow list, not a lost host (pings tell that): ask once more.
                log.notice("application list timed out; asking again")
            } catch {
                log.error("application list failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    /// A tile showing this app appeared: fetches its icon unless it's here
    /// or coming. Tiles appearing together are fetched together.
    func needIcon(forApplicationAt path: String) {
        guard applicationIcons[path] == nil, requestedIcons.insert(path).inserted else { return }
        iconBatch.append(path)
        guard iconBatch.count == 1 else { return }
        Task {
            // A screenful of tiles appears within a few frames.
            try? await Task.sleep(for: .milliseconds(30))
            let paths = iconBatch
            iconBatch.removeAll()
            let images = await client.fetchImages(paths.map { .applicationIcon(path: $0) })
            for path in paths {
                if let data = images[.applicationIcon(path: path)] {
                    applicationIcons[path] = data
                } else {
                    // Missing (or the connection dropped): a tile appearing again asks again.
                    requestedIcons.remove(path)
                }
            }
        }
    }

    /// Opens the app on the host; its window opens here when it appears.
    func launch(_ application: HostApplication) {
        launchRequested = Date()
        client.launchApplication(path: application.path)
    }

    /// Quits the app on the host. The list follows once it has gone (an app
    /// may first ask to save, so look again a little later too).
    func quit(_ application: HostApplication, force: Bool) {
        client.quitApplication(path: application.path, force: force)
        Task {
            for delay in [1.0, 4.0] {
                try? await Task.sleep(for: .seconds(delay))
                await loadApplications()
            }
        }
    }

    /// The bundle of a window's app on the host: as the host names it, or,
    /// from hosts that predate that, the listed app with its bundle ID.
    func applicationPath(of window: WindowSummary) -> String? {
        if let path = window.applicationPath { return path }
        guard let bundle = window.bundleIdentifier else { return nil }
        return applications?.applications.first { $0.bundleIdentifier == bundle }?.path
    }

    /// Quits a window's app on the host; the window list follows once it
    /// has gone (after any question to save).
    func quitApplication(of window: WindowSummary, force: Bool) {
        guard let path = applicationPath(of: window) else { return }
        client.quitApplication(path: path, force: force)
        Task {
            for delay in [1.0, 4.0] {
                try? await Task.sleep(for: .seconds(delay))
                await refresh(thumbnails: false)
            }
        }
    }

    /// Lists the host's windows, then fetches their apps' missing icons and
    /// (`thumbnails`) fresh thumbnails. The next refresh waits for those,
    /// so a slow network gets fewer, not more.
    func refresh(thumbnails withThumbnails: Bool = true) async {
        guard state == .connected, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let listing: WindowListing
        do {
            listing = try await client.listWindows()
        } catch {
            log.error("listing failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        self.listing = listing
        if listing.missingPermissions != missingPermissions {
            missingPermissions = listing.missingPermissions
            for mirror in mirrors.values { mirror.updateNotice() }
            for desktop in desktops.values { desktop.updateNotice() }
        }
        let ids = Set(listing.windows.map(\.windowID))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        let bundles = Set(listing.windows.compactMap(\.bundleIdentifier)).filter { windowIcons[$0] == nil }
        var wanted = bundles.sorted().map { HostImage.windowIcon(bundleIdentifier: $0) }
        if withThumbnails { wanted += listing.windows.map { .thumbnail(windowID: $0.windowID, maximumPixels: 480) } }
        for (image, data) in await client.fetchImages(wanted) {
            switch image {
            case .windowIcon(let bundle): windowIcons[bundle] = data
            case .thumbnail(let windowID, _) where self.listing?.windows.contains(where: { $0.windowID == windowID }) == true:
                thumbnails[windowID] = data
            default: break
            }
        }
    }

    func open(_ window: WindowSummary) {
        if let existing = mirrors.values.first(where: { $0.windowID == window.windowID }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        pendingOpen.insert(window.windowID)
        client.openWindow(window.windowID)
    }

    /// Why input won't reach the host, if it can't: shown on mirrors and in the picker.
    var inputBlockedReason: String? {
        if missingPermissions.contains("accessibility") || missingPermissions.contains("post-events") {
            return String(localized: "\(hostName) hasn’t given AnyRemote Accessibility permission, so clicks and typing won’t work.")
        }
        return nil
    }

    var captureBlockedReason: String? {
        missingPermissions.contains("screen-recording") ? String(localized: "\(hostName) hasn’t given AnyRemote Screen Recording permission, so window contents can’t be shown.") : nil
    }

    // MARK: Events

    private func handle(_ event: RemoteHostClient.Event) {
        switch event {
        case .connected:
            break
        case .disconnected(let reason):
            stopClipboardSharing()
            RemoteDragCoordinator.shared.connectionClosed(self)
            let hadMirrors = !mirrors.isEmpty || !desktops.isEmpty
            for mirror in mirrors.values { mirror.hostDisconnected(reason: reason) }
            mirrors.removeAll()
            openWindowIDs.removeAll()
            let closing = desktops.values
            desktops.removeAll()
            openDisplayIDs.removeAll()
            for desktop in closing { desktop.close() }
            if hadMirrors, state != .disconnected {
                let alert = NSAlert()
                alert.messageText = String(localized: "Disconnected from “\(hostName)”")
                alert.informativeText = FriendlyText.message(reason ?? "Disconnected.")
                DispatchQueue.main.async { alert.runModal() }
            }
            children.values.forEach { $0.close() }
            children.removeAll()
            let openPopups = popups.values
            popups.removeAll()
            openPopups.forEach { $0.hostEnded() }
            if state != .disconnected { state = .failed(reason ?? "Disconnected.") }
            missingPermissions = []
            onClosed?()
        case .streamStarted(let description):
            streamStarted(description)
        case let .streamMoved(streamID, frame, title, windowID):
            if let mirror = mirrors[streamID] {
                if let windowID, windowID != mirror.windowID {
                    openWindowIDs.remove(mirror.windowID)
                    openWindowIDs.insert(windowID)
                    mirror.hostWindowChanged(windowID)
                }
                mirror.hostFrameChanged(frame, title: title)
                for child in children.values where child.parentStreamID == streamID { child.reposition() }
            } else if let child = children[streamID] {
                child.hostFrameChanged(frame)
            } else if let desktop = desktops[streamID] {
                desktop.hostFrameChanged(frame, title: title)
            } else {
                popups[streamID]?.hostFrameChanged(frame)
            }
        case let .streamEnded(streamID, reason):
            popups.removeValue(forKey: streamID)?.hostEnded()
            if let mirror = mirrors.removeValue(forKey: streamID) {
                openWindowIDs.remove(mirror.windowID)
                mirror.hostEnded(reason: reason)
            } else if streamID == 0 {
                log.notice("open failed: \(reason, privacy: .public)")
            }
            if let child = children.removeValue(forKey: streamID) { child.close() }
            if let desktop = desktops.removeValue(forKey: streamID) {
                openDisplayIDs.remove(desktop.displayID)
                desktop.hostEnded(reason: reason)
            }
        case let .resizeApplied(streamID, size):
            mirrors[streamID]?.hostResizeApplied(size)
        case .cursor(let image):
            applyCursor(image)
        case let .menuBar(streamID, applicationName, menus):
            mirrors[streamID]?.menuBarArrived(applicationName: applicationName, menus: menus)
        case let .hostReport(streamID, report):
            mirrors[streamID]?.hostReport = report
            desktops[streamID]?.hostReport = report
        case let .windowControls(streamID, controls):
            mirrors[streamID]?.controls = controls
        case let .windowStateRequest(streamID, request):
            mirrors[streamID]?.applyHostStateRequest(request)
        case let .caret(streamID, rect, font):
            mirrors[streamID]?.setCaret(rect, font: font)
            desktops[streamID]?.setCaret(rect, font: font)
        case .microphone(let state):
            if state == .denied { MicrophoneSharing.explainDenial(hostName: hostName) }
        case let .hostDragBegan(streamID, manifest):
            RemoteDragCoordinator.shared.hostDragBegan(connection: self, streamID: streamID, manifest: manifest)
        case let .statusItemMenu(id, menus):
            RemoteStatusItems.shared.showMenu(menus, itemID: id, from: self)
        case .notification(let notification):
            RemoteNotifications.shared.show(notification, from: self)
        case .badges(let badges):
            guard badges != self.badges else { return }
            self.badges = badges
            NotificationCenter.default.post(name: .mirrorsChanged, object: nil)
        }
    }

    private func streamStarted(_ description: StreamDescription) {
        switch description.role {
        case .window:
            if let existing = mirrors[description.streamID] {
                existing.window?.makeKeyAndOrderFront(nil)
                return
            }
            var requested = pendingOpen.remove(description.windowID) != nil
            if let launchRequested, Date().timeIntervalSince(launchRequested) < 25 {
                self.launchRequested = nil
                requested = true
                onLaunchedWindow?()
            }
            let mirror = MirrorWindowController(connection: self, description: description)
            mirror.onClose = { [weak self, unowned mirror] in
                guard let self else { return }
                self.mirrors[description.streamID] = nil
                self.openWindowIDs.remove(mirror.windowID)
                for (id, child) in self.children where child.parentStreamID == description.streamID {
                    child.close()
                    self.children[id] = nil
                }
                self.client.detach(streamID: description.streamID)
            }
            mirrors[description.streamID] = mirror
            openWindowIDs.insert(description.windowID)
            // A window asked for from the menu bar panel opens while another
            // app is active; bring it forward, as the user is waiting for it.
            if requested { NSApp.activate() }
            mirror.showWindow(nil)
            mirror.start()
            onOpenedMirror?(mirror)
        case .display:
            if let existing = desktops[description.streamID] {
                existing.window?.makeKeyAndOrderFront(nil)
                return
            }
            let desktop = DesktopWindowController(connection: self, description: description)
            desktop.onClose = { [weak self] in
                guard let self else { return }
                self.desktops[description.streamID] = nil
                self.openDisplayIDs.remove(description.windowID)
                for id in description.tileStreamIDs ?? [] where id != description.streamID {
                    self.client.detach(streamID: id, closeOnHost: false)
                }
                self.client.detach(streamID: description.streamID)
            }
            desktops[description.streamID] = desktop
            openDisplayIDs.insert(description.windowID)
            NSApp.activate()
            desktop.showWindow(nil)
            desktop.start()
            onOpenedDesktop?(desktop)
        case .child:
            guard let parentID = description.parentStreamID, let parent = mirrors[parentID] else {
                client.send(.closeStream(streamID: description.streamID))
                return
            }
            let child = ChildWindowController(connection: self, description: description, parent: parent)
            children[description.streamID] = child
            child.start()
        case .popup:
            let popup = PopupWindowController(connection: self, description: description)
            popup.onClose = { [weak self] in
                self?.popups[description.streamID] = nil
                self?.client.detach(streamID: description.streamID)
            }
            popups[description.streamID] = popup
            popup.start()
            RemoteStatusItems.shared.onPopup?(popup)
        }
    }

    private func applyCursor(_ image: CursorImage) {
        if let cached = cursorImages[image.seed] {
            currentCursor = cached
        } else if let png = image.png, let nsImage = NSImage(data: png) {
            nsImage.size = image.pointSize
            let cursor = NSCursor(image: nsImage, hotSpot: image.hotSpot)
            if cursorImages.count > 64 { cursorImages.removeAll() }
            cursorImages[image.seed] = cursor
            currentCursor = cursor
        }
        for mirror in mirrors.values { mirror.cursorChanged() }
        for desktop in desktops.values { desktop.cursorChanged() }
        for child in children.values { child.cursorChanged() }
        for popup in popups.values { popup.cursorChanged() }
    }
}

/// Lets callbacks off the main thread refer back to a connection without keeping it.
private final class WeakConnection: @unchecked Sendable {
    weak var value: HostConnection?
    init(_ value: HostConnection) { self.value = value }
}

enum ComputerNameProvider {
    static var name: String { Host.current().localizedName ?? "Mac" }
}
