import AnyRemoteMedia
import AnyRemoteNetwork
import AnyRemoteWire
import Foundation
import Network
import OSLog

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "Client")

public struct ApplicationListing: Sendable {
    public var applications: [HostApplication]
}

/// Images come separately (`RemoteHostClient.fetchImages`).
public struct WindowListing: Sendable {
    public var windows: [WindowSummary]
    public var displays: [DisplaySummary]
    /// Host permissions missing right now ("screen-recording", "accessibility", "post-events").
    public var missingPermissions: [String]
}

/// Viewer side of a connection to one host.
///
/// Control messages travel over the sealed TCP channel; video arrives as
/// sealed UDP datagrams on a socket the viewer opens toward the host's
/// datagram port and keeps alive, so it works through stateful firewalls.
public final class RemoteHostClient: @unchecked Sendable {
    public enum Event: Sendable {
        case connected(HostWelcome)
        case disconnected(String?)
        case streamStarted(StreamDescription)
        case streamMoved(streamID: UInt16, frame: CGRect, title: String, windowID: UInt32?)
        case streamEnded(streamID: UInt16, reason: String)
        case resizeApplied(streamID: UInt16, size: CGSize)
        case cursor(CursorImage)
        case menuBar(streamID: UInt16, applicationName: String, menus: [MenuNode])
        case hostReport(streamID: UInt16, HostStreamReport)
        case windowControls(streamID: UInt16, WindowControls)
        case windowStateRequest(streamID: UInt16, HostWindowStateRequest)
        case caret(streamID: UInt16, rect: CGRect?, font: CaretFont?)
        /// This Mac's microphone opened or closed for the host, or the host
        /// wanted it and it isn't allowed here.
        case microphone(MicrophoneState)
        /// A drag began on the host under this viewer's press.
        case hostDragBegan(streamID: UInt16, DragManifest)
        /// A notification appeared on the host.
        case notification(HostNotification)
        /// The host's Dock badges changed (all of them).
        case badges([HostBadge])
        /// A menu bar item clicked from here opened this menu on the host.
        case statusItemMenu(id: String, [MenuNode])
    }

    public enum MicrophoneState: Sendable, Equatable {
        case off
        case on
        /// The host wanted the microphone, but this Mac doesn't allow AnyRemote to use it.
        case denied
    }

    /// How the host is reached: this Mac's network, or the embedded tailnet node.
    public let route: HostRoute
    public var endpoint: NWEndpoint { route.endpoint }
    public let clock = RemoteClock()
    private let credential: PairingCredential
    private let viewerName: String
    private let videoCapabilities: VideoCapabilities?
    /// The screen being worked on, told to the host when connecting.
    public var screen: ViewerScreen?
    private let queue = DispatchQueue(label: "anyremote.client", qos: .userInteractive)
    private let socketQueue = DispatchQueue(label: "anyremote.client.udp", qos: .userInteractive)

    // Queue-confined.
    private var control: ControlConnection?
    private var socket: DatagramSocket?
    private var hostAddress: SocketAddress?
    private var sealer: DatagramSealer?
    private var timers: [DispatchSourceTimer] = []
    private var clockSync = ClockSync()
    private var nextPingID: UInt32 = 0
    private var lastPongNanos: UInt64 = 0
    private var nextRequestID: UInt32 = 0
    private var listings: [UInt32: CheckedContinuation<WindowListing, Error>] = [:]
    private var applicationListings: [UInt32: CheckedContinuation<ApplicationListing, Error>] = [:]
    private var statusItemListings: [UInt32: CheckedContinuation<[HostStatusItem], Error>] = [:]
    private var connectContinuation: CheckedContinuation<HostWelcome, Error>?
    private var finished = false
    public private(set) var welcome: HostWelcome?

    // Socket-queue state behind a lock (also read when attaching).
    private let receiverLock = NSLock()
    private var receivers: [UInt16: WindowStreamReceiver] = [:]
    private var opener: DatagramOpener?
    private var audioReceiver: AudioStreamReceiver?
    private var audioVolume = 1.0

    // Queue-confined.
    private var wantsAudio = false
    private var maximumBitRate: Int?
    private var frameRate = FrameRate.standard
    private var offersMicrophone = false
    private var notices = NoticeSubscription(notifications: false, badges: false)
    private var microphone: ViewerMicrophone?

    // Queue-confined.
    private var transfer: FileTransferChannel?
    private let transferLock = NSLock()
    /// Serves the host's fetches of items this viewer offered in a drag.
    /// Called on a queue of the client's.
    nonisolated(unsafe) public var dragResolver: FileTransferChannel.Resolver?

    /// Delivered on the main queue.
    public var onEvent: (@MainActor @Sendable (Event) -> Void)?

    public init(route: HostRoute, credential: PairingCredential, viewerName: String,
                videoCapabilities: VideoCapabilities? = nil) {
        self.route = route
        self.credential = credential
        self.viewerName = viewerName
        self.videoCapabilities = videoCapabilities
    }

    public convenience init(endpoint: NWEndpoint, credential: PairingCredential, viewerName: String) {
        self.init(route: .network(endpoint), credential: credential, viewerName: viewerName)
    }

    /// Round trip of the latest ping, in milliseconds. Thread-safe, and never
    /// waits for the client's queue: the main thread reads it every second.
    public var roundTripMilliseconds: Double? {
        receiverLock.lock()
        defer { receiverLock.unlock() }
        return latestRoundTripNanos.map { Double($0) / 1_000_000 }
    }
    private var latestRoundTripNanos: UInt64? // under receiverLock

    // MARK: Connection

    public func connect(takeOver: Bool = false) async throws -> HostWelcome {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                connectContinuation = continuation
                let control = ControlConnection(transport: route.makeStream(),
                                                role: .viewer(credential: credential, viewerName: viewerName), queue: queue)
                control.onSecured = { [weak self, weak control] info in
                    self?.secured(info)
                    control?.send(.authenticate(viewerName: self?.viewerName ?? "", takeOver: takeOver,
                                                screen: self?.screen, videoCapabilities: self?.videoCapabilities))
                }
                control.onMessage = { [weak self] message in self?.handle(message) }
                control.onClose = { [weak self] error in
                    self?.finish(error.map(Self.describe) ?? "The host closed the connection.",
                                 error: error as? ConnectionError)
                }
                self.control = control
                control.start()
                let timeout = DispatchSource.makeTimerSource(queue: queue)
                timeout.schedule(deadline: .now() + 10)
                timeout.setEventHandler { [weak self] in
                    guard let self, self.connectContinuation != nil else { return }
                    self.finish(ConnectionError.timedOut.localizedDescription)
                }
                timeout.resume()
                timers.append(timeout)
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? ConnectionError { return error.localizedDescription }
        if let error = error as? NWError {
            switch error {
            case .posix(.ECONNREFUSED): return "The host refused the connection. Is AnyRemote running there?"
            case .posix(.ETIMEDOUT), .posix(.EHOSTUNREACH), .posix(.ENETUNREACH): return "The host is unreachable."
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }

    public func disconnect() {
        queue.async { [self] in
            control?.close(after: .goodbye(reason: "Viewer disconnected."))
            finish(nil)
        }
    }

    private func secured(_ info: SecureSessionInfo) {
        sealer = DatagramSealer(key: info.keys.datagramViewerToHost, sessionID: info.sessionID)
        receiverLock.lock()
        opener = DatagramOpener(key: info.keys.datagramHostToViewer, sessionID: info.sessionID)
        reachedID = info.peerID
        connectedAddress = control?.remoteEndpoint?.numericHost
        receiverLock.unlock()
    }

    /// The host answered the hello: a failure after this is the host's
    /// (a refusal, a version), not the route's. Thread-safe.
    public var reachedHost: Bool { reachedHostID != nil }
    /// The ID the host answered the hello with. Thread-safe.
    public var reachedHostID: String? { receiverLock.withLock { reachedID } }
    private var reachedID: String? // under receiverLock

    /// The numeric address the control connection reached, once it did. Thread-safe.
    public var connectedHost: String? { receiverLock.withLock { connectedAddress } }
    private var connectedAddress: String? // under receiverLock

    private func didConnect(_ welcome: HostWelcome) {
        self.welcome = welcome
        lastPongNanos = HostClock.nowNanos()
        // Video comes back to the address our keepalives come from.
        if let (socket, address) = try? route.makeDatagramSocket(connectedHost: control?.remoteEndpoint?.numericHost,
                                                                 port: welcome.datagramPort, queue: socketQueue) {
            socket.onReceive = { [weak self] batch in self?.route(batch) }
            socket.resume()
            self.socket = socket
            hostAddress = address
            sendKeepalive()
        } else {
            log.error("could not open the datagram socket toward the host")
        }
        schedule(every: .milliseconds(500)) { [weak self] in self?.sendKeepalive() }
        schedule(every: .seconds(1)) { [weak self] in self?.tick() }
        // A burst of pings converges the clock estimate quickly.
        for index in 0..<6 {
            queue.asyncAfter(deadline: .now() + .milliseconds(index * 40)) { [weak self] in self?.ping() }
        }
        // Ahead of any stream the viewer opens, so none starts above it.
        if let maximumBitRate { control?.send(.maximumBitRate(maximumBitRate)) }
        if frameRate != FrameRate.standard { control?.send(.frameRate(frameRate)) }
        if wantsAudio { control?.send(.audio(enabled: true)) }
        if offersMicrophone { control?.send(.microphone(enabled: true)) }
        if !notices.isEmpty { control?.send(.notices(notices)) }
        openTransfer()
        connectContinuation?.resume(returning: welcome)
        connectContinuation = nil
        emit(.connected(welcome))
    }

    private func schedule(every interval: DispatchTimeInterval, _ handler: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: handler)
        timer.resume()
        timers.append(timer)
    }

    private func sendKeepalive() {
        guard let socket, let hostAddress, let sealer,
              let datagram = try? sealer.seal(DatagramKind.keepaliveDatagram) else { return }
        if !socket.send(datagram, to: hostAddress) {
            receiverLock.lock()
            keepaliveFailures += 1
            receiverLock.unlock()
        }
    }

    private func ping() {
        nextPingID &+= 1
        control?.send(.ping(id: nextPingID, viewerTime: HostClock.nowNanos()))
    }

    private func tick() {
        ping()
        if HostClock.nowNanos() - lastPongNanos > 6_000_000_000 {
            finish("The host stopped responding.")
            return
        }
        receiverLock.lock()
        let current = receivers
        receiverLock.unlock()
        for (streamID, receiver) in current {
            let report = receiver.takeReport()
            control?.send(.receiverReport(streamID: streamID, framesReceived: report.framesReceived,
                                          framesDropped: report.framesDropped,
                                          queuingMilliseconds: report.queuingMilliseconds))
        }
    }

    /// `error` replaces the generic rejection for the connect call when it
    /// says more (another protocol, with the host's version).
    private func finish(_ reason: String?, error connectError: ConnectionError? = nil) {
        guard !finished else { return }
        finished = true
        transfer?.close()
        transfer = nil
        timers.forEach { $0.cancel() }
        timers.removeAll()
        socket?.cancel()
        socket = nil
        let error = ConnectionError.rejected(reason ?? "Disconnected.")
        if case .incompatible? = connectError {
            connectContinuation?.resume(throwing: connectError!)
        } else {
            connectContinuation?.resume(throwing: error)
        }
        connectContinuation = nil
        listings.values.forEach { $0.resume(throwing: error) }
        applicationListings.values.forEach { $0.resume(throwing: error) }
        applicationListings.removeAll()
        statusItemListings.values.forEach { $0.resume(throwing: error) }
        statusItemListings.removeAll()
        listings.removeAll()
        receiverLock.lock()
        let current = receivers
        receivers.removeAll()
        receiverLock.unlock()
        current.values.forEach { $0.close() }
        replaceAudioReceiver(with: nil)
        microphone?.stop()
        microphone = nil
        emit(.disconnected(reason))
    }

    // MARK: Messages

    private func handle(_ message: ControlMessage) {
        switch message {
        case .welcome(let welcome):
            didConnect(welcome)
        case .rejected(let reason), .goodbye(let reason):
            control?.close()
            finish(reason)
        case let .pong(_, viewerTime, hostTime):
            let now = HostClock.nowNanos()
            lastPongNanos = now
            clockSync.add(viewerSent: viewerTime, hostTime: hostTime, viewerReceived: now)
            if let best = clockSync.best { clock.update(offsetNanos: best.offsetNanos) }
            let roundTrip = clockSync.latestRoundTripNanos
            receiverLock.lock()
            latestRoundTripNanos = roundTrip
            receiverLock.unlock()
        case let .windowList(requestID, windows, displays, missing):
            listings.removeValue(forKey: requestID)?.resume(returning: WindowListing(
                windows: windows, displays: displays, missingPermissions: missing))
        case let .applicationList(requestID, applications):
            applicationListings.removeValue(forKey: requestID)?.resume(
                returning: ApplicationListing(applications: applications))
        case let .statusItems(requestID, items):
            statusItemListings.removeValue(forKey: requestID)?.resume(returning: items)
        case let .statusItemMenu(id, menus):
            emit(.statusItemMenu(id: id, menus))
        case .streamStarted(let description):
            emit(.streamStarted(description))
        case let .streamMoved(streamID, frame, title, windowID):
            emit(.streamMoved(streamID: streamID, frame: frame, title: title, windowID: windowID))
        case let .streamEnded(streamID, reason):
            emit(.streamEnded(streamID: streamID, reason: reason))
        case let .resizeApplied(streamID, size):
            emit(.resizeApplied(streamID: streamID, size: size))
        case .cursor(let image):
            emit(.cursor(image))
        case let .menuBar(streamID, applicationName, menus):
            emit(.menuBar(streamID: streamID, applicationName: applicationName, menus: menus))
        case let .hostReport(streamID, report):
            emit(.hostReport(streamID: streamID, report))
        case let .windowControls(streamID, controls):
            emit(.windowControls(streamID: streamID, controls))
        case let .windowStateRequest(streamID, request):
            emit(.windowStateRequest(streamID: streamID, request))
        case let .caret(streamID, rect, font):
            emit(.caret(streamID: streamID, rect: rect, font: font))
        case let .pasteboardOffer(offer):
            transferLock.withLock { clipboard }?.receive(offer)
        case .audioStream(let format):
            startAudio(format)
        case .microphoneWanted(let wanted):
            microphoneWanted(wanted)
        case let .hostDragBegan(streamID, manifest):
            emit(.hostDragBegan(streamID: streamID, manifest))
        case .hostNotification(let notification):
            emit(.notification(notification))
        case .badges(let badges):
            emit(.badges(badges))
        default:
            log.debug("unexpected message from host")
        }
    }

    private func emit(_ event: Event) {
        let callback = onEvent
        DispatchQueue.main.async { callback?(event) }
    }

    /// Thread-safe.
    public func send(_ message: ControlMessage) {
        queue.async { [self] in control?.send(message) }
    }

    /// How long a list may take. Separate from the pings that tell whether
    /// the host is there: a slow list fails on its own, and the caller may ask again.
    static let listTimeout: TimeInterval = 10

    /// Sends a list request and fails it with `timedOut` if no answer comes in time.
    private func request<Value>(_ pending: ReferenceWritableKeyPath<RemoteHostClient, [UInt32: CheckedContinuation<Value, Error>]>,
                                _ message: @escaping @Sendable (UInt32) -> ControlMessage) async throws -> Value {
        // Key paths aren't Sendable; this one names a queue-confined property.
        nonisolated(unsafe) let pending = pending
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !finished, let control else {
                    continuation.resume(throwing: ConnectionError.closed)
                    return
                }
                nextRequestID &+= 1
                let requestID = nextRequestID
                self[keyPath: pending][requestID] = continuation
                control.send(message(requestID))
                queue.asyncAfter(deadline: .now() + Self.listTimeout) { [self] in
                    guard let continuation = self[keyPath: pending].removeValue(forKey: requestID) else { return }
                    log.notice("list request \(requestID) timed out")
                    continuation.resume(throwing: ConnectionError.timedOut)
                }
            }
        }
    }

    public func listWindows() async throws -> WindowListing {
        try await request(\.listings) { .listWindows(requestID: $0) }
    }

    /// Icons and thumbnails for the lists, over the transfer connection so
    /// they never hold up input. Returns those that arrived (none without
    /// a transfer connection).
    public func fetchImages(_ images: [HostImage]) async -> [HostImage: Data] {
        guard !images.isEmpty else { return [:] }
        guard let channel = transferLock.withLock({ currentTransfer }) else { return [:] }
        return await withCheckedContinuation { continuation in
            channel.fetchImages(images) { continuation.resume(returning: $0) }
        }
    }

    public func openWindow(_ windowID: UInt32) { send(.openWindow(windowID: windowID)) }

    /// Streams a whole host display (full desktop).
    public func openDisplay(_ displayID: UInt32) { send(.openDisplay(displayID: displayID)) }

    /// Dynamic resolution: the host desktop takes this size (points), or its own with nil.
    public func setDesktopSize(streamID: UInt16, size: CGSize?) { send(.desktopSize(streamID: streamID, size: size)) }

    /// The items on the right of the host's menu bar.
    public func listStatusItems() async throws -> [HostStatusItem] {
        try await request(\.statusItemListings) { .listStatusItems(requestID: $0) }
    }

    public func listApplications() async throws -> ApplicationListing {
        try await request(\.applicationListings) { .listApplications(requestID: $0) }
    }

    public func launchApplication(path: String) { send(.launchApplication(path: path)) }

    public func quitApplication(path: String, force: Bool) { send(.quitApplication(path: path, force: force)) }

    // MARK: Drag and drop

    /// A second sealed connection for dragged files, so a large copy never
    /// waits in line with input. Reopened if it drops while connected.
    private func openTransfer() {
        guard !finished, let session = control?.session else { return }
        let token = SessionKeys.randomNonce()
        control?.send(.transferToken(token))
        let transferQueue = DispatchQueue(label: "anyremote.client.transfer", qos: .userInitiated)
        let connection = ControlConnection(transport: route.makeStream(bulk: true),
                                           role: .viewer(credential: credential, viewerName: viewerName), queue: transferQueue)
        let channel = FileTransferChannel(connection: connection, ready: false)
        connection.onSecured = { [weak connection, weak channel] _ in
            connection?.send(.transfer(.attach(sessionID: session.sessionID, token: token)))
            channel?.markReady()
        }
        channel.resolve = { [weak self] dragID, itemID, reply in
            guard let resolver = self?.dragResolver else { return reply(nil) }
            resolver(dragID, itemID, reply)
        }
        channel.providePasteboard = { [weak self] offerID, item, type, reply in
            guard let clipboard = self?.transferLock.withLock({ self?.clipboard }) else { return reply(nil) }
            clipboard.provide(offerID, item, type, reply)
        }
        channel.onClose = { [weak self, weak channel] in
            guard let self else { return }
            self.queue.asyncAfter(deadline: .now() + 2) {
                guard !self.finished, self.transfer === channel else { return }
                log.notice("transfer connection closed; reopening")
                self.openTransfer()
            }
        }
        transfer = channel
        transferLock.lock()
        currentTransfer = channel
        transferLock.unlock()
        connection.start()
    }

    private var currentTransfer: FileTransferChannel? // under transferLock
    private var clipboard: ClipboardLink? // under transferLock

    // MARK: Clipboard

    /// Where this connection's clipboard sharing goes on this Mac: the
    /// host's offers to `receive`, its fetches to `provide`. Both are called
    /// on queues of the client's.
    public struct ClipboardLink: Sendable {
        public var receive: @Sendable (PasteboardOffer) -> Void
        public var provide: FileTransferChannel.PasteboardProvider

        public init(receive: @escaping @Sendable (PasteboardOffer) -> Void,
                    provide: @escaping FileTransferChannel.PasteboardProvider) {
            self.receive = receive
            self.provide = provide
        }
    }

    /// Where the host's offers and fetches go, or nil to drop them.
    /// Thread-safe. Telling the host (`.pasteboardSharing`) is the caller's.
    public func setClipboard(_ link: ClipboardLink?) {
        transferLock.withLock { clipboard = link }
    }

    /// Fetches one type of what the host's clipboard offered. Thread-safe;
    /// `completion` gets nil when it's unavailable.
    public func fetchPasteboard(offerID: UInt32, item: Int, type: String,
                                completion: @escaping @Sendable (Data?) -> Void) {
        guard let channel = transferLock.withLock({ currentTransfer }) else { return completion(nil) }
        channel.fetchPasteboard(offerID: offerID, item: item, type: type, completion: completion)
    }

    /// Fetches an item of the host's drag. Thread-safe; callbacks run on a
    /// queue of the channel's.
    @discardableResult
    public func fetchDragItem(dragID: UInt32, itemID: UInt32, to destination: URL,
                              progress: @escaping @Sendable (Int64) -> Void = { _ in },
                              completion: @escaping @Sendable (Result<URL, Error>) -> Void) -> FileTransferChannel.Fetch? {
        transferLock.lock()
        let channel = currentTransfer
        transferLock.unlock()
        guard let channel else {
            completion(.failure(FileTransferChannel.TransferError.closed))
            return nil
        }
        return channel.fetch(dragID: dragID, itemID: itemID, to: destination, progress: progress,
                             completion: completion)
    }

    /// The viewer's drag over the host's surfaces.
    public func sendDrag(_ event: DragEvent) { send(.drag(event)) }

    // MARK: Notifications

    /// Asks the host for its notifications and Dock badges (or to stop).
    public func setNotices(_ subscription: NoticeSubscription) {
        queue.async { [self] in
            guard subscription != notices else { return }
            notices = subscription
            if welcome != nil { control?.send(.notices(subscription)) }
        }
    }

    // MARK: Video

    /// Caps the bit rate of each stream from this host (nil: the host's own
    /// ceilings). Takes effect on the open streams right away.
    public func setMaximumBitRate(_ bitRate: Int?) {
        queue.async { [self] in
            guard bitRate != maximumBitRate else { return }
            maximumBitRate = bitRate
            if welcome != nil { control?.send(.maximumBitRate(bitRate)) }
        }
    }

    /// Frames a second to show this host's windows and desktops at (nil:
    /// 60). Takes effect on the open streams right away.
    public func setFrameRate(_ rate: Int?) {
        queue.async { [self] in
            let rate = FrameRate.clamped(rate ?? FrameRate.standard)
            guard rate != frameRate else { return }
            frameRate = rate
            if welcome != nil { control?.send(.frameRate(rate)) }
        }
    }

    // MARK: Sound

    /// Asks the host for the sound of what this viewer shows (or to stop it).
    public func setAudio(enabled: Bool) {
        queue.async { [self] in
            wantsAudio = enabled
            // Before the welcome the host only accepts authentication; the
            // wish is sent once connected then.
            if welcome != nil { control?.send(.audio(enabled: enabled)) }
            if !enabled { replaceAudioReceiver(with: nil) }
        }
    }

    /// Thread-safe. How loud the host's sound plays here, 0–1 (see
    /// `AudioStreamReceiver.setVolume`); kept for streams that start later.
    public func setAudioVolume(_ volume: Double) {
        receiverLock.lock()
        audioVolume = volume
        let receiver = audioReceiver
        receiverLock.unlock()
        receiver?.setVolume(volume)
    }

    /// Sound statistics since the last call, while sound plays.
    public func takeAudioReport() -> AudioStreamReceiver.Report? {
        receiverLock.lock()
        let receiver = audioReceiver
        receiverLock.unlock()
        return receiver?.takeReport()
    }

    private func startAudio(_ format: AudioStreamFormat?) {
        guard let format, wantsAudio, !finished else {
            replaceAudioReceiver(with: nil)
            return
        }
        do {
            let receiver = try AudioStreamReceiver(format: format)
            receiver.remoteClock = clock
            replaceAudioReceiver(with: receiver)
            log.notice("playing the host's sound")
        } catch {
            log.error("sound decoder unavailable: \(String(describing: error), privacy: .public)")
            replaceAudioReceiver(with: nil)
        }
    }

    private func replaceAudioReceiver(with receiver: AudioStreamReceiver?) {
        receiverLock.lock()
        let previous = audioReceiver
        audioReceiver = receiver
        receiver?.setVolume(audioVolume)
        receiverLock.unlock()
        previous?.close()
    }

    // MARK: Microphone

    /// Lets apps on the host record from this Mac's microphone (or stops it).
    public func setMicrophone(enabled: Bool) {
        queue.async { [self] in
            offersMicrophone = enabled
            if welcome != nil { control?.send(.microphone(enabled: enabled)) }
            if !enabled {
                microphone?.stop()
                microphone = nil
            }
        }
    }

    private func microphoneWanted(_ wanted: Bool) {
        guard offersMicrophone, !finished else { return }
        if wanted, microphone == nil {
            guard let socket, let hostAddress, let sealer else { return }
            microphone = ViewerMicrophone(
                queue: queue,
                sendDatagram: { datagram in
                    guard let sealed = try? sealer.seal(datagram) else { return }
                    socket.send(sealed, to: hostAddress)
                },
                sendControl: { [weak self] message in self?.send(message) },
                onState: { [weak self] state in self?.emit(.microphone(state)) })
        }
        microphone?.setWanted(wanted)
    }

    // MARK: Video

    /// Starts decoding a stream. `onFrame` runs on a decoder thread.
    @discardableResult
    public func attach(streamID: UInt16, stats: PipelineStats,
                       onFrame: @escaping @Sendable (DecodedFrame) -> Void) -> WindowStreamReceiver {
        let receiver = WindowStreamReceiver(streamID: streamID, stats: stats, onFrame: onFrame) { [weak self] in
            self?.send(.requestKeyframe(streamID: streamID))
        }
        receiver.remoteClock = clock
        receiverLock.lock()
        let previous = receivers.updateValue(receiver, forKey: streamID)
        receiverLock.unlock()
        previous?.close()
        send(.requestKeyframe(streamID: streamID))
        return receiver
    }

    public func detach(streamID: UInt16, closeOnHost: Bool = true) {
        receiverLock.lock()
        let receiver = receivers.removeValue(forKey: streamID)
        receiverLock.unlock()
        receiver?.close()
        if closeOnHost { send(.closeStream(streamID: streamID)) }
    }

    private static let simulatedLoss = Double(ProcessInfo.processInfo.environment["ANYREMOTE_DROP"] ?? "") ?? 0

    /// UDP from the host so far: datagrams received, those that didn't open
    /// (wrong session or key), and keepalives that failed to send.
    public var datagramCounts: (received: Int, unreadable: Int, keepaliveFailures: Int) {
        receiverLock.lock()
        defer { receiverLock.unlock() }
        return (datagramsReceived, datagramsUnreadable, keepaliveFailures)
    }
    private var datagramsReceived = 0 // under receiverLock
    private var datagramsUnreadable = 0
    private var keepaliveFailures = 0

    private func route(_ batch: [(Data, SocketAddress)]) {
        receiverLock.lock()
        defer { receiverLock.unlock() }
        datagramsReceived += batch.count
        guard var opener else {
            datagramsUnreadable += batch.count
            return
        }
        var grouped: [UInt16: [Data]] = [:]
        for (datagram, _) in batch {
            // Development: simulated packet loss (`ANYREMOTE_DROP=0.02`).
            if Self.simulatedLoss > 0, Double.random(in: 0..<1) < Self.simulatedLoss { continue }
            guard let plaintext = try? opener.open(datagram) else {
                datagramsUnreadable += 1
                continue
            }
            guard plaintext.count >= 4 else { continue }
            let kind = plaintext[plaintext.startIndex + 1]
            if kind == DatagramKind.audio {
                audioReceiver?.receive(plaintext)
                continue
            }
            guard kind == DatagramKind.video else { continue }
            let start = plaintext.startIndex
            let streamID = UInt16(plaintext[start + 2]) << 8 | UInt16(plaintext[start + 3])
            grouped[streamID, default: []].append(plaintext)
        }
        self.opener = opener
        for (streamID, datagrams) in grouped {
            receivers[streamID]?.receive(datagrams)
        }
    }
}
