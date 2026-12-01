import Testing
@testable import AnyRemoteMedia

@Suite struct ScreenCaptureTests {
    @Test func missingCallbackTimesOutAndLateSuccessIsIgnored() async {
        typealias Completion = @Sendable (Result<Int, Error>) -> Void
        let (callbacks, registration) = AsyncStream<Completion>.makeStream()
        let operation = Task {
            try await ScreenCapture.perform(.screenshot, timeout: .milliseconds(20)) { finish in
                registration.yield(finish)
            } as Int
        }
        var iterator = callbacks.makeAsyncIterator()
        let finish = await iterator.next()

        await #expect(throws: ScreenCapture.Failure.timeout(.screenshot)) { try await operation.value }
        finish?(.success(1))
        registration.finish()
    }

    @Test func duplicateCallbacksKeepTheFirstResult() async throws {
        let value: Int = try await ScreenCapture.perform(.start) { finish in
            finish(.success(42))
            finish(.failure(ScreenCapture.Failure.missingResult(.start)))
        }
        #expect(value == 42)
    }

    @Test func captureStartRetriesOnceAndPropagatesTheSecondTimeout() async {
        var attempts = 0
        var resets = 0
        await #expect(throws: ScreenCapture.Failure.timeout(.firstFrame)) {
            try await ScreenCapture.retryStart("test window", reset: { resets += 1 }) {
                attempts += 1
                if attempts == 1 { throw ScreenCapture.Failure.timeout(.start) }
                throw ScreenCapture.Failure.timeout(.firstFrame)
            }
        }
        #expect(attempts == 2)
        #expect(resets == 1)
    }
}
