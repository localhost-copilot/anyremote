import AnyRemoteNetwork
import AnyRemoteWire
import Darwin
import Foundation

struct HerdrCommand: Sendable {
    let executable: URL
    let environment: [String: String]

    /// Host-local configuration. No viewer fields are used for lookup or launch.
    static func locate() -> HerdrCommand? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let inherited = ProcessInfo.processInfo.environment
        let path = inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var environment = ["HOME": home.path, "PATH": path, "TMPDIR": NSTemporaryDirectory(),
                           "USER": NSUserName(), "LOGNAME": NSUserName()]
        for name in ["LANG", "LC_ALL", "HC_SESSION", "HC_SOCKET", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"] {
            environment[name] = inherited[name]
        }
        let candidates = [
            home.appendingPathComponent(".local/bin/hc"),
            home.appendingPathComponent(".local/share/herdr-core/current/Contents/MacOS/herdr-core"),
        ] + path.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("hc")
        }
        guard let executable = candidates.first(where: isExecutable)
                ?? loginShellExecutable(environment: environment) else { return nil }
        return HerdrCommand(executable: executable, environment: environment)
    }

    var isInstalled: Bool { Self.isExecutable(executable) }

    private static func isExecutable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        return files.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isExecutableFile(atPath: url.path)
    }

    private static func loginShellExecutable(environment: [String: String]) -> URL? {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var storage = [CChar](repeating: 0, count: 4096)
        let shell = storage.withUnsafeMutableBufferPointer { buffer in
            guard getpwuid_r(getuid(), &entry, buffer.baseAddress, buffer.count, &found) == 0,
                  found != nil, let value = entry.pw_shell else { return "/bin/zsh" }
            return String(cString: value)
        }
        guard shell.hasPrefix("/"),
              let child = try? HerdrProcess(executable: URL(fileURLWithPath: shell),
                                           arguments: ["-lc", "command -v hc"], environment: environment) else { return nil }
        defer { child.stop() }
        let deadline = DispatchTime.now() + .seconds(2)
        var bytes = Data()
        while bytes.count < 4096 {
            var descriptor = pollfd(fd: child.descriptor, events: Int16(POLLIN), revents: 0)
            let now = DispatchTime.now()
            guard now < deadline,
                  poll(&descriptor, 1, Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)) > 0
            else { return nil }
            guard let chunk = child.read(maximum: 4096 - bytes.count) else {
                guard let path = String(data: bytes, encoding: .utf8)?.split(whereSeparator: \.isNewline).last,
                      path.hasPrefix("/") else { return nil }
                let executable = URL(fileURLWithPath: String(path))
                return isExecutable(executable) ? executable : nil
            }
            bytes.append(chunk)
        }
        return nil
    }
}

/// The socketpair gives the child blocking stdin/stdout, with a host end that
/// can be shut down without racing an in-progress read or write.
private final class HerdrProcess: @unchecked Sendable {
    let descriptor: Int32
    private var pid: pid_t
    private let lock = NSLock()

    init(executable: URL, arguments: [String], environment: [String: String]) throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw Self.posixError(errno) }
        defer { Darwin.close(sockets[1]) }
        var started = false
        defer { if !started { Darwin.close(sockets[0]) } }
        let descriptor = sockets[0]
        try Self.check(fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 ? 0 : errno)
        let childDescriptor = fcntl(sockets[1], F_DUPFD_CLOEXEC, 3)
        guard childDescriptor >= 0 else { throw Self.posixError(errno) }
        defer { Darwin.close(childDescriptor) }

        var suppressPipe: Int32 = 1
        var sendTimeout = timeval(tv_sec: 8, tv_usec: 0)
        try Self.check(setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &suppressPipe,
                                  socklen_t(MemoryLayout<Int32>.size)) == 0 ? 0 : errno)
        try Self.check(setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout,
                                  socklen_t(MemoryLayout<timeval>.size)) == 0 ? 0 : errno)

        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try Self.check(posix_spawnattr_setpgroup(&attributes, 0))
        try Self.check(posix_spawnattr_setflags(&attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))

        var files: posix_spawn_file_actions_t?
        try Self.check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        try Self.check(posix_spawn_file_actions_adddup2(&files, childDescriptor, STDIN_FILENO))
        try Self.check(posix_spawn_file_actions_adddup2(&files, childDescriptor, STDOUT_FILENO))
        try Self.check(posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0))

        var argv = ([executable.lastPathComponent] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        try Self.check(posix_spawn(&pid, executable.path, &files, &attributes, &argv, &envp))
        self.descriptor = descriptor
        self.pid = pid
        started = true
    }

    deinit {
        stop()
        Darwin.close(descriptor)
    }

    func read(maximum: Int) -> Data? {
        var bytes = Data(count: maximum)
        while true {
            let count = bytes.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            bytes.removeSubrange(count..<maximum)
            return bytes
        }
    }

    func write(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let count = send(descriptor, base.advanced(by: offset), raw.count - offset, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    func stop() {
        lock.withLock {
            guard pid > 0 else { return }
            let child = pid
            pid = 0
            shutdown(descriptor, SHUT_RDWR)
            // The child remains unreaped until this signal, so its PID cannot
            // have been reused by an unrelated process group.
            kill(-child, SIGKILL)
            DispatchQueue.global(qos: .utility).async {
                while waitpid(child, nil, 0) < 0, errno == EINTR {}
            }
        }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func check(_ result: Int32) throws {
        if result != 0 { throw posixError(result) }
    }
}

/// A dedicated sealed connection in each direction. Each side reads one
/// bounded chunk at a time and waits for the other transport to accept it.
final class HerdrBridge: @unchecked Sendable {
    static let maximumChunkSize = 32 * 1024
    static let maximumChannels = 4

    private let connection: ControlConnection
    private let process: HerdrProcess
    private let queue: DispatchQueue
    private let readQueue = DispatchQueue(label: "anyremote.herdr.stdout")
    private let writeQueue = DispatchQueue(label: "anyremote.herdr.stdin")
    private let networkWriteTimeout: DispatchTimeInterval
    private let networkWriteTimer: DispatchSourceTimer
    private let onClose: @Sendable () -> Void
    private var closed = false
    private var networkWriteDeadline: DispatchTime?

    init(command: HerdrCommand, connection: ControlConnection, queue: DispatchQueue,
         networkWriteTimeout: DispatchTimeInterval = .seconds(8),
         onClose: @escaping @Sendable () -> Void) throws {
        self.connection = connection
        self.queue = queue
        self.networkWriteTimeout = networkWriteTimeout
        self.onClose = onClose
        process = try HerdrProcess(executable: command.executable, arguments: ["connect"], environment: command.environment)
        networkWriteTimer = DispatchSource.makeTimerSource(queue: queue)
        networkWriteTimer.setEventHandler { [weak self] in
            guard let self, let deadline = self.networkWriteDeadline, .now() >= deadline else { return }
            self.close()
        }
        networkWriteTimer.schedule(deadline: .distantFuture)
        networkWriteTimer.resume()
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        connection.onClose = { [weak self] _ in self?.close() }
        connection.receiveSealedBytes(maximumChunkSize: Self.maximumChunkSize) { [weak self] bytes, resume in
            self?.writeQueue.async { [weak self] in
                guard let self else { return }
                if self.process.write(bytes) { resume() }
                else { self.queue.async { [weak self] in self?.close() } }
            }
        }
        connection.send(.herdrOpened)
        readNext()
    }

    private func readNext() {
        guard !closed else { return }
        readQueue.async { [weak self] in
            guard let self else { return }
            let bytes = self.process.read(maximum: Self.maximumChunkSize)
            self.queue.async { [weak self] in
                guard let self, !self.closed else { return }
                guard let bytes else { return self.close() }
                self.sendToViewer(bytes)
            }
        }
    }

    private func sendToViewer(_ bytes: Data) {
        let deadline = DispatchTime.now() + networkWriteTimeout
        networkWriteDeadline = deadline
        networkWriteTimer.schedule(deadline: deadline)
        connection.send(data: bytes) { [weak self] in
            guard let self, !self.closed else { return }
            self.networkWriteDeadline = nil
            self.networkWriteTimer.schedule(deadline: .distantFuture)
            self.readNext()
        }
    }

    func close() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed else { return }
        closed = true
        networkWriteTimer.cancel()
        process.stop()
        connection.close()
        onClose()
    }
}
