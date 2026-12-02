import AnyRemoteNetwork
import AnyRemoteWire
import Foundation
import Network
import os
import Testing
@testable import AnyRemoteHost

@Suite(.serialized, .timeLimit(.minutes(1))) struct HerdrBridgeTests {
    @Test func gatesAdoptionAndClosesAllChannelsOnDisableOrParentEnd() async throws {
        // A fixed local executable stands in for hc and round-trips opaque bytes.
        let home = Self.scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HostSettingsStore(directory: home)
        let command = try Self.echoCommand(in: home)
        let service = HostService(settings: store, options: .init(port: 0, advertise: false))
        service.locateHerdr = { command }
        try service.start()
        defer { service.stop() }
        let credential = store.loopbackCredential
        let otherCredential = store.credential(forPeer: "other-bridge-test", name: "Other fixture")
        let endpoint = try await Self.endpoint(service)
        let token = SessionKeys.randomNonce()
        let disabled = Peer(endpoint: endpoint, credential: credential)
        defer { disabled.connection.close() }
        let welcome = try await disabled.authenticate(token: token)
        #expect(welcome.features == nil)
        let blocked = Peer(endpoint: endpoint, credential: credential)
        defer { blocked.connection.close() }
        try await blocked.open(parent: disabled.sessionID, token: token, expecting: .herdrUnavailable(reason: .disabled))

        store.update { $0.allowsTerminalsAndAgents = true }
        service.settingsChanged()
        // The original parent remains usable even though its welcome omitted herdr.
        let parent = disabled

        let wrongCredential = Peer(endpoint: endpoint, credential: otherCredential)
        defer { wrongCredential.connection.close() }
        try await wrongCredential.open(parent: parent.sessionID, token: token, expecting: .herdrUnavailable(reason: .unavailable))
        let wrongToken = Peer(endpoint: endpoint, credential: credential)
        defer { wrongToken.connection.close() }
        try await wrongToken.open(parent: parent.sessionID, token: SessionKeys.randomNonce(),
                                  expecting: .herdrUnavailable(reason: .unavailable))

        let channels = (0..<4).map { _ in Peer(endpoint: endpoint, credential: credential) }
        defer { channels.forEach { $0.connection.close() } }
        for viewer in channels { try await viewer.open(parent: parent.sessionID, token: token) }
        #expect(service.currentStatus.herdrChannelCount == 4)
        let fifth = Peer(endpoint: endpoint, credential: credential)
        defer { fifth.connection.close() }
        try await fifth.open(parent: parent.sessionID, token: token, expecting: .herdrUnavailable(reason: .unavailable))

        let bytes = Data((0..<32_768).map { UInt8(truncatingIfNeeded: $0 * 31) })
        channels[0].connection.send(data: bytes)
        var echoed = Data()
        while echoed.count < bytes.count { echoed.append(try await channels[0].nextBytes()) }
        #expect(echoed == bytes)
        channels[0].connection.send(data: Data(count: 32_769))
        try await channels[0].waitForClose()
        #expect(service.currentStatus.herdrChannelCount == 3)

        store.update { $0.allowsTerminalsAndAgents = false }
        service.settingsChanged()
        for viewer in channels.dropFirst() { try await viewer.waitForClose() }
        #expect(service.currentStatus.herdrChannelCount == 0)

        store.update { $0.allowsTerminalsAndAgents = true }
        service.settingsChanged()
        let afterToggle = Peer(endpoint: endpoint, credential: credential)
        defer { afterToggle.connection.close() }
        try await afterToggle.open(parent: parent.sessionID, token: token)
        parent.connection.close()
        try await afterToggle.waitForClose()
        #expect(service.currentStatus.herdrChannelCount == 0)
    }

    @Test func featureIsAbsentWhenHerdrIsUnavailable() async throws {
        let home = Self.scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HostSettingsStore(directory: home)
        store.update { $0.allowsTerminalsAndAgents = true }
        let credential = store.loopbackCredential
        let service = HostService(settings: store, options: .init(port: 0, advertise: false))
        let installed = OSAllocatedUnfairLock(initialState: false)
        let executable = try Self.echoCommand(in: home)
        service.locateHerdr = { installed.withLock { $0 } ? executable : nil }
        try service.start()
        defer { service.stop() }
        let endpoint = try await Self.endpoint(service)
        let token = SessionKeys.randomNonce()
        let parent = Peer(endpoint: endpoint, credential: credential)
        defer { parent.connection.close() }
        let welcome = try await parent.authenticate(token: token)
        #expect(welcome.features == nil)
        let secondary = Peer(endpoint: endpoint, credential: credential)
        defer { secondary.connection.close() }
        try await secondary.open(parent: parent.sessionID, token: token, expecting: .herdrUnavailable(reason: .notInstalled))
        installed.withLock { $0 = true }
        let retry = Peer(endpoint: endpoint, credential: credential)
        defer { retry.connection.close() }
        try await retry.open(parent: parent.sessionID, token: token)
    }

    @Test func stalledNetworkWriteClosesTheBridgeButIdleDoesNot() async throws {
        let home = Self.scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let command = try Self.echoCommand(in: home)
        var descriptors: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let credential = PairingCredential.generate()
        let queue = DispatchQueue(label: "anyremote.herdr.stall-test")
        let transport = BlockedWriteTransport(descriptor: descriptors[0])
        let host = ControlConnection(transport: transport,
                                     role: .host(credentials: { _ in .found(credential) },
                                                 hostID: "fixture", hostName: "Fixture", sessionID: 1), queue: queue)
        let viewer = Peer(transport: SocketStreamTransport(descriptor: descriptors[1], remoteEndpoint: nil),
                          credential: credential)
        let bridges = OSAllocatedUnfairLock<HerdrBridge?>(initialState: nil)
        defer {
            viewer.connection.close()
            host.close()
            bridges.withLock { $0 = nil }
        }
        host.onMessage = { [weak host] _ in
            guard let host, let bridge = try? HerdrBridge(command: command, connection: host, queue: queue,
                                                          networkWriteTimeout: .milliseconds(150), onClose: {}) else {
                host?.close()
                return
            }
            bridges.withLock { $0 = bridge }
            bridge.start()
        }
        host.start()
        try await viewer.open(parent: 2, token: SessionKeys.randomNonce())
        try await Task.sleep(for: .milliseconds(250))
        viewer.connection.send(data: Data([1, 2, 3]))
        try await viewer.waitForClose()
        #expect(transport.blocked.withLock { $0 })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ANYREMOTE_TEST_HERDR"] == "1"))
    func realHcConnectCarriesFramedHelloThroughTheSealedBridge() async throws {
        // A short private socket path leaves room for herdr's holder suffix.
        let root = URL(fileURLWithPath: "/private/tmp/ar-hc-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = try #require(HerdrCommand.locate())
        let command = HerdrCommand(executable: installed.executable, environment: [
            "HOME": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh",
            "HC_SESSION": "anyremote-test", "HC_SOCKET": root.appendingPathComponent("hc.sock").path,
            "XDG_STATE_HOME": root.path, "XDG_CONFIG_HOME": root.path,
        ])
        defer { Self.stopIsolatedCore(command) }
        let store = HostSettingsStore(directory: root.appendingPathComponent("host"))
        store.update { $0.allowsTerminalsAndAgents = true }
        let credential = store.loopbackCredential
        let service = HostService(settings: store, options: .init(port: 0, advertise: false))
        service.locateHerdr = { command }
        try service.start()
        defer { service.stop() }
        let endpoint = try await Self.endpoint(service)
        let parent = Peer(endpoint: endpoint, credential: credential)
        defer { parent.connection.close() }
        let token = SessionKeys.randomNonce()
        let welcome = try await parent.authenticate(token: token)
        #expect(welcome.features == ["herdr"])
        let secondary = Peer(endpoint: endpoint, credential: credential)
        defer { secondary.connection.close() }
        try await secondary.open(parent: parent.sessionID, token: token)
        let hello = #"{"jsonrpc":"2.0","id":1,"method":"hello","params":{"framed":true}}"# + "\n"
        secondary.connection.send(data: Data(hello.utf8))
        var response = Data()
        while !response.contains(10), response.count < 32_768 {
            response.append(try await secondary.nextBytes())
        }
        // Never use a synthesized expectation that could dump the raw reply.
        var valid = false
        if let end = response.firstIndex(of: 10),
           let reply = try? JSONSerialization.jsonObject(with: Data(response[..<end])) as? [String: Any],
           let result = reply["result"] as? [String: Any] {
            valid = reply["id"] as? Int == 1 && result["framed"] as? Bool == true
        }
        #expect(valid)
        secondary.connection.close()
        try await secondary.waitForClose()
    }

    private static func stopIsolatedCore(_ command: HerdrCommand) {
        guard let socket = command.environment["HC_SOCKET"], FileManager.default.fileExists(atPath: socket) else { return }
        let stop = Process()
        stop.executableURL = command.executable
        stop.arguments = ["server", "stop"]
        stop.environment = command.environment
        stop.standardInput = FileHandle.nullDevice
        stop.standardOutput = FileHandle.nullDevice
        stop.standardError = FileHandle.nullDevice
        guard (try? stop.run()) != nil else { return }
        let done = DispatchSemaphore(value: 0)
        stop.terminationHandler = { _ in done.signal() }
        if stop.isRunning, done.wait(timeout: .now() + 5) == .timedOut { stop.terminate() }
    }

    private static func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("anyremote-herdr-test-\(UUID().uuidString)")
    }

    private static func echoCommand(in home: URL) throws -> HerdrCommand {
        let executable = home.appendingPathComponent("hc-test")
        try Data("#!/bin/sh\nexec /bin/cat\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return HerdrCommand(executable: executable, environment: [:])
    }

    private final class BlockedWriteTransport: StreamTransport, @unchecked Sendable {
        private let base: SocketStreamTransport
        let blocked = OSAllocatedUnfairLock(initialState: false)
        init(descriptor: Int32) {
            base = SocketStreamTransport(descriptor: descriptor, remoteEndpoint: nil)
        }
        var stateHandler: (@Sendable (StreamTransportState) -> Void)? {
            get { base.stateHandler }
            set { base.stateHandler = newValue }
        }
        var remoteEndpoint: NWEndpoint? { base.remoteEndpoint }
        var pathMTU: Int? { base.pathMTU }
        var isTailnet: Bool { base.isTailnet }
        func start(queue: DispatchQueue) { base.start(queue: queue) }
        func cancel() { base.cancel() }
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
            base.receive(maximumLength: maximumLength, completion: completion)
        }
        func send(_ data: Data, completion: @escaping @Sendable () -> Void) {
            if data.dropFirst(4).first == ControlFrame.Kind.sealedData.rawValue {
                blocked.withLock { $0 = true }
            } else {
                base.send(data, completion: completion)
            }
        }
    }

    private static func endpoint(_ service: HostService) async throws -> NWEndpoint {
        for _ in 0..<100 {
            if let port = service.port, port != 0, let endpointPort = NWEndpoint.Port(rawValue: port) {
                return .hostPort(host: "127.0.0.1", port: endpointPort)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ConnectionError.timedOut
    }

    private final class Peer: @unchecked Sendable {
        private enum Failure: Error { case keyExchange, closedBeforeKeyExchange, welcome, tokenBarrier, data, close }
        let connection: ControlConnection
        private let ready = DispatchSemaphore(value: 0)
        private let done = DispatchSemaphore(value: 0)
        private let handshake = OSAllocatedUnfairLock(initialState: false)
        private var control: AsyncStream<ControlMessage>.Iterator
        private var bytes: AsyncStream<Data>.Iterator
        var sessionID: UInt32 { connection.session!.sessionID }

        convenience init(endpoint: NWEndpoint, credential: PairingCredential) {
            self.init(transport: NetworkStreamTransport(NWConnection(to: endpoint, using: ControlConnection.parameters())),
                      credential: credential)
        }

        init(transport: any StreamTransport, credential: PairingCredential) {
            let queue = DispatchQueue(label: "anyremote.herdr.test")
            connection = ControlConnection(transport: transport,
                                           role: .viewer(credential: credential, viewerName: "Herdr fixture"), queue: queue)
            let (messages, incoming) = AsyncStream.makeStream(of: ControlMessage.self)
            let (data, raw) = AsyncStream.makeStream(of: Data.self)
            control = messages.makeAsyncIterator()
            bytes = data.makeAsyncIterator()
            connection.onMessage = { incoming.yield($0) }
            connection.onData = { raw.yield($0) }
            connection.onSecured = { [ready, handshake] _ in
                handshake.withLock { $0 = true }
                ready.signal()
            }
            connection.onClose = { [ready, done] _ in
                ready.signal()
                done.signal()
                incoming.finish()
                raw.finish()
            }
        }

        private func start() async throws {
            connection.start()
            try await Self.wait(for: ready, failure: .keyExchange)
            guard handshake.withLock({ $0 }) else { throw Failure.closedBeforeKeyExchange }
        }

        func authenticate(token: Data) async throws -> HostWelcome {
            try await start()
            connection.send(.authenticate(viewerName: "Herdr fixture", takeOver: false))
            guard case let .welcome(welcome) = await control.next() else { throw Failure.welcome }
            connection.send(.transferToken(token))
            connection.send(.ping(id: 1, viewerTime: 2))
            guard case .pong(id: 1, viewerTime: 2, _) = await control.next() else { throw Failure.tokenBarrier }
            return welcome
        }

        func open(parent: UInt32, token: Data, expecting expected: ControlMessage = .herdrOpened) async throws {
            try await start()
            connection.send(.herdrOpen(sessionID: parent, token: token))
            let matches = await control.next() == expected
            #expect(matches)
            guard matches else { throw ConnectionError.timedOut }
        }

        func nextBytes() async throws -> Data {
            guard let next = await bytes.next() else { throw Failure.data }
            return next
        }

        func waitForClose() async throws {
            try await Self.wait(for: done, failure: .close)
        }

        private static func wait(for semaphore: DispatchSemaphore, failure: Failure) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global().async {
                    if semaphore.wait(timeout: .now() + 5) == .success { continuation.resume() }
                    else { continuation.resume(throwing: failure) }
                }
            }
        }
    }
}
