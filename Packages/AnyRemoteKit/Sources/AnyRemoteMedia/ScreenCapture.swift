import Foundation
import OSLog
import ScreenCaptureKit

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "Capture")

/// ScreenCaptureKit can drop a completion handler after losing its service
/// connection. Bridge the callback APIs so that capture and teardown still finish.
package enum ScreenCapture {
    enum Operation: String {
        case enumerate = "listing shareable content"
        case screenshot = "taking a screenshot"
        case start = "starting capture"
        case stop = "stopping capture"
        case update = "updating capture"
        case firstFrame = "waiting for the first frame"
    }

    enum Failure: LocalizedError, Equatable {
        case timeout(Operation)
        case missingResult(Operation)

        var errorDescription: String? {
            switch self {
            case let .timeout(operation): "ScreenCaptureKit timed out while \(operation.rawValue)."
            case let .missingResult(operation): "ScreenCaptureKit returned no result while \(operation.rawValue)."
            }
        }
    }

    static let deadline: DispatchTimeInterval = .seconds(5)

    /// ScreenCaptureKit supplies these immutable lists on its callback queue.
    package struct ShareableContent: @unchecked Sendable {
        package let windows: [SCWindow]
        package let displays: [SCDisplay]
        package let applications: [SCRunningApplication]
    }

    package static func shareableContent(excludingDesktopWindows: Bool) async throws -> ShareableContent {
        try await perform(.enumerate) { finish in
            SCShareableContent.getExcludingDesktopWindows(excludingDesktopWindows, onScreenWindowsOnly: true) { content, error in
                let snapshot = content.map {
                    ShareableContent(windows: $0.windows, displays: $0.displays, applications: $0.applications)
                }
                finish(result(snapshot, error: error, operation: .enumerate))
            }
        }
    }

    package static func screenshot(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        try await perform(.screenshot) { finish in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
                finish(result($0, error: $1, operation: .screenshot))
            }
        }
    }

    /// Keep installation and submission on the same queue so a close cannot
    /// stop the stream before its start has been submitted. A usable frame
    /// proves capture is running even if ScreenCaptureKit drops its callback.
    static func start(_ stream: SCStream, on queue: DispatchQueue, install: (StartAttempt) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.sync {
                let attempt = StartAttempt(queue: queue, completion: continuation)
                do { try install(attempt) } catch {
                    attempt.fail(error)
                    return
                }
                attempt.submit(stream)
            }
        }
    }

    static func retryStart(_ source: String, reset: () async -> Void, start: () async throws -> Void) async throws {
        do {
            try await start()
        } catch where isRetryableStart(error) {
            log.notice("retrying capture start for \(source, privacy: .public): \(error.localizedDescription, privacy: .public)")
            await reset()
            try await start()
        }
    }

    private static func isRetryableStart(_ error: Error) -> Bool {
        switch error {
        case Failure.timeout(.start), Failure.timeout(.firstFrame):
            return true
        case let error as SCStreamError:
            return error.code == .failedApplicationConnectionInterrupted
        default:
            return false
        }
    }

    /// Confined to the capture queue. The start callback, first frame and
    /// delegate error can arrive in any order.
    final class StartAttempt: @unchecked Sendable {
        private let queue: DispatchQueue
        private var completion: CheckedContinuation<Void, Error>?
        private var callbackSucceeded = false
        private var failed = false

        init(queue: DispatchQueue, completion: CheckedContinuation<Void, Error>) {
            self.queue = queue
            self.completion = completion
        }

        func submit(_ stream: SCStream) {
            queue.asyncAfter(deadline: .now() + ScreenCapture.deadline) { [weak self] in
                guard let self, completion != nil else { return }
                let failure = Failure.timeout(callbackSucceeded ? .firstFrame : .start)
                log.error("\(failure.localizedDescription, privacy: .public)")
                fail(failure)
            }
            stream.startCapture { [weak self] error in
                guard let self else { return }
                queue.async { [self] in
                    if let error { fail(error) }
                    else { callbackSucceeded = true }
                }
            }
        }

        func receivedFrame() {
            let continuation = completion
            completion = nil
            continuation?.resume()
        }

        /// Returns true if the failure belongs to startup, including repeats
        /// from the callback and delegate for an already failed attempt.
        @discardableResult
        func fail(_ error: Error) -> Bool {
            guard let continuation = completion else { return failed }
            failed = true
            completion = nil
            continuation.resume(throwing: error)
            return true
        }
    }

    static func stop(_ stream: SCStream) async {
        _ = try? await perform(.stop) { finish in
            stream.stopCapture { finish(result((), error: $0, operation: .stop)) }
        }
    }

    static func update(_ stream: SCStream, configuration: SCStreamConfiguration,
                       completion: @escaping @Sendable (Error?) -> Void) {
        withDeadline(.update, completion: { (result: Result<Void, Error>) in
            switch result {
            case .success: completion(nil)
            case let .failure(error): completion(error)
            }
        }) { finish in
            stream.updateConfiguration(configuration) { finish(result((), error: $0, operation: .update)) }
        }
    }

    private static func result<Value>(_ value: Value?, error: Error?, operation: Operation) -> Result<Value, Error> {
        if let error { return .failure(error) }
        if let value { return .success(value) }
        return .failure(Failure.missingResult(operation))
    }

    static func perform<Value: Sendable>(
        _ operation: Operation, timeout: Duration = .seconds(5),
        _ begin: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            withDeadline(operation, timeout: timeout, completion: { continuation.resume(with: $0) }, begin)
        }
    }

    private static func withDeadline<Value: Sendable>(
        _ operation: Operation, timeout: Duration = .seconds(5),
        completion: @escaping @Sendable (Result<Value, Error>) -> Void,
        _ begin: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) {
        let pending = PendingCompletion(completion)
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            pending.finish(.failure(Failure.timeout(operation)), operation: operation)
        }
        begin { result in
            pending.finish(result, operation: operation)
            deadline.cancel()
        }
    }

    private final class PendingCompletion<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: (@Sendable (Result<Value, Error>) -> Void)?

        init(_ completion: @escaping @Sendable (Result<Value, Error>) -> Void) {
            self.completion = completion
        }

        func finish(_ result: Result<Value, Error>, operation: Operation) {
            let callback = lock.withLock {
                let callback = completion
                completion = nil
                return callback
            }
            guard let callback else { return }
            if case let .failure(error) = result, !(error is CancellationError) {
                log.error("ScreenCaptureKit error while \(operation.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            callback(result)
        }
    }
}
