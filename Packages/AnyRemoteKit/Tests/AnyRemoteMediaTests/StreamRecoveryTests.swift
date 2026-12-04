import AnyRemoteWire
import CoreVideo
import Foundation
import Testing
@testable import AnyRemoteMedia

/// A stream that loses its last frame before a pause recovers without
/// waiting for the picture to change again (one desktop strip stuck while
/// the others moved).
@Suite(.serialized) struct StreamRecoveryTests {
    @Test func adjacentCapturesCanFinishOutOfDecodeOrder() {
        var gather = StripGather<String>()
        #expect(gather.insert("a0", time: 1, mask: 3, bit: 1).startTimer)
        #expect(gather.insert("b0", time: 2, mask: 3, bit: 1).ready.isEmpty)
        #expect(gather.insert("a1", time: 1, mask: 3, bit: 2).ready == ["a0", "a1"])
        #expect(gather.insert("b1", time: 2, mask: 3, bit: 2).ready == ["b0", "b1"])
        #expect(gather.expire(1).isEmpty)
        #expect(gather.incompleteCount == 0)
    }

    @Test func newerDirtyUpdateCarriesOlderStripsAndLateRepairIsImmediate() {
        var gather = StripGather<String>()
        _ = gather.insert("a0", time: 1, mask: 3, bit: 1)
        #expect(gather.insert("b2", time: 2, mask: 4, bit: 4).ready == ["a0", "b2"])
        #expect(gather.incompleteCount == 1)
        #expect(gather.insert("a1", time: 1, mask: 3, bit: 2).ready == ["a1"])
        #expect(gather.expire(1).isEmpty)
    }

    @Test func incompleteCapturesKeepTheirOwnDeadlineAndBound() {
        var gather = StripGather<Int>()
        _ = gather.insert(1, time: 1, mask: 3, bit: 1)
        _ = gather.insert(2, time: 2, mask: 3, bit: 1)
        let third = gather.insert(3, time: 3, mask: 3, bit: 1)
        #expect(third.ready == [1])
        #expect(third.startTimer)
        #expect(gather.expire(1).isEmpty)
        #expect(gather.expire(2) == [2])
        #expect(gather.insert(4, time: 3, mask: 3, bit: 2).ready == [3, 4])
    }

    // A long delay, so a loaded machine can't stretch the gaps between the
    // frames below into pauses; the checks wait for the resends to come.

    @Test func resendsTheLastFrameOfAPause() async throws {
        let sent = Sent()
        let resend = TrailingFrameResend(delay: .milliseconds(300)) { sent.append($0) }
        resend.sent([Data([1])], streamID: 1)
        resend.sent([Data([2])], streamID: 1) // replaces the first: only the last goes again
        resend.sent([Data([3])], streamID: 2)
        try await Self.waitFor { sent.values.count >= 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(Set(sent.values) == [[Data([2])], [Data([3])]])
    }

    @Test func resendsOnlyTheLastFragmentOfALargeFrame() async throws {
        let sent = Sent()
        let resend = TrailingFrameResend(delay: .milliseconds(300)) { sent.append($0) }
        resend.sent((0..<40).map { Data([UInt8($0)]) }, streamID: 1)
        try await Self.waitFor { !sent.values.isEmpty }
        #expect(sent.values == [[Data([39])]])
    }

    @Test func movingStreamsAndStoppedOnesAreNotResent() async throws {
        let sent = Sent()
        let resend = TrailingFrameResend(delay: .milliseconds(300)) { sent.append($0) }
        // A moving stream: only its last frame goes again, after it stops.
        for index in 0..<6 { resend.sent([Data([UInt8(index)])], streamID: 1) }
        try await Self.waitFor { !sent.values.isEmpty }
        #expect(sent.values == [[Data([5])]])
        resend.sent([Data([9])], streamID: 1)
        resend.cancel()
        try await Task.sleep(for: .milliseconds(600))
        #expect(sent.values == [[Data([5])]])
    }

    private static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Nothing arrives at all (the first keyframe, or the one asked for
    /// after loss, was lost): the receiver keeps asking on its own.
    @Test func asksAgainForAKeyframeWithNothingArriving() async throws {
        let requests = Counter()
        let receiver = WindowStreamReceiver(streamID: 1, onFrame: { _ in }, onKeyframeRequest: { requests.increment() })
        defer { receiver.close() }
        try await Self.waitFor { requests.value >= 3 }
        #expect(requests.value >= 3)
    }

    /// A frame lost in part, then silence: a keyframe is asked for.
    @Test func asksForAKeyframeWhenAPartReceivedFrameGoesQuiet() async throws {
        let frames = try await Self.encodedFrames(count: 2, keyframes: true)
        let requests = Counter()
        let decoded = Counter()
        let receiver = WindowStreamReceiver(streamID: 1, onFrame: { _ in decoded.increment() },
                                            onKeyframeRequest: { requests.increment() })
        defer { receiver.close() }
        receiver.receive(try Self.datagrams(frames[0]))
        for _ in 0..<200 where decoded.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(decoded.value == 1)
        let before = requests.value
        // Complete frames and nothing more: no request.
        try await Task.sleep(for: .milliseconds(500))
        #expect(requests.value == before)
        let parts = try Self.datagrams(frames[1])
        #expect(parts.count > 1)
        let sentPart = HostClock.nowNanos()
        receiver.receive(Array(parts.prefix(1)))
        try await Self.waitFor { requests.value > before }
        #expect(requests.value > before)
        // Not while the rest may still be on its way.
        #expect(HostClock.nowNanos() - sentPart >= 250_000_000)
    }

    @Test func trailingProbeKeepsTheMissingDeltaDecodable() async throws {
        let frames = try await Self.encodedFrames(count: 2, keyframes: false)
        try #require(!frames[1].isKeyframe)
        let requests = Counter()
        let decoded = Counter()
        let receiver = WindowStreamReceiver(streamID: 1, onFrame: { _ in decoded.increment() },
                                            onKeyframeRequest: { requests.increment() })
        defer { receiver.close() }
        receiver.receive(try Self.datagrams(frames[0]))
        try await Self.waitFor { decoded.value == 1 }
        // Let the initial attach request's rate limit expire.
        try await Task.sleep(for: .milliseconds(120))
        let parts = try VideoFragmenter.fragment(frames[1].serialized(), streamID: 1,
                                                frameSequence: frames[1].sequence,
                                                maximumDatagramSize: VideoFragmentHeader.size + 1)
        try #require(parts.count > TrailingFrameResend.wholeFrameDatagrams)
        let before = requests.value
        receiver.receive(Array(parts.dropFirst()))
        try await Task.sleep(for: .milliseconds(65))
        receiver.receive([parts[parts.count - 1]])
        try await Self.waitFor { requests.value > before }
        #expect(requests.value > before)
        receiver.receive([parts[0]])
        try await Self.waitFor { decoded.value == 2 }
        #expect(decoded.value == 2)
    }

    /// The next keyframe waits for the link to carry those sent; strips that
    /// recover together wait for all of theirs.
    @Test func keyframeLinkAddsUpStrips() {
        let alone = KeyframeLink()
        alone.sent(crossing: 100, now: 1000)
        #expect(!alone.allows(now: 1099))
        #expect(alone.allows(now: 1100))
        let shared = KeyframeLink()
        for _ in 0..<4 { shared.sent(crossing: 100, now: 1000) }
        #expect(!shared.allows(now: 1399))
        #expect(shared.allows(now: 1400))
        // Sent after the link went idle: counted from then.
        shared.sent(crossing: 100, now: 5000)
        #expect(!shared.allows(now: 5099))
    }

    /// A strip's recovery keyframe holds back the next strip's on a slow
    /// link; each one alone would have been granted.
    @Test func stripsShareTheKeyframeSpacing() async throws {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, attributes, &buffer)
        let pixels = try #require(buffer)
        let link = KeyframeLink()
        let frames = Frames()
        // 10 kbps per encoder: a keyframe of a few kilobytes takes seconds to cross.
        let configuration = HEVCEncoder.Configuration(averageBitRate: 10_000)
        let first = HEVCEncoder(configuration: configuration, link: link, linkShare: 2) { frames.append($0.frame) }
        let second = HEVCEncoder(configuration: configuration, link: link, linkShare: 2) { frames.append($0.frame) }
        defer { first.invalidate(); second.invalidate() }
        for encoder in [first, second] {
            let before = frames.values.count
            encoder.encode(CapturedFrame(pixelBuffer: pixels, captureTimeNanos: HostClock.nowNanos(),
                                         deliveredTimeNanos: HostClock.nowNanos(),
                                         pointSize: CGSize(width: 320, height: 180), scale: 2))
            for _ in 0..<200 where frames.values.count == before { try await Task.sleep(for: .milliseconds(5)) }
        }
        try #require(frames.values.count == 2)
        // The streams' first keyframes don't count; a viewer's request after loss does.
        #expect(first.requestRecoveryKeyframe())
        first.encode(CapturedFrame(pixelBuffer: pixels, captureTimeNanos: HostClock.nowNanos(),
                                   deliveredTimeNanos: HostClock.nowNanos(),
                                   pointSize: CGSize(width: 320, height: 180), scale: 2))
        for _ in 0..<200 where frames.values.count == 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(frames.values.last?.isKeyframe == true)
        #expect(!second.requestRecoveryKeyframe())
    }

    @Test func unknownDirtyRectsSendEveryStrip() {
        #expect(DisplayCaptureSession.dirtyRects(nil) == nil)
        #expect(DisplayCaptureSession.dirtyRects([Any]()) == [])
        let rect = CGRect(x: 0, y: 10, width: 20, height: 30)
        #expect(DisplayCaptureSession.dirtyRects([rect.dictionaryRepresentation]) == [rect])
        #expect(DisplayCaptureSession.dirtyRects([NSValue(rect: rect)]) == [rect])
        #expect(DisplayCaptureSession.dirtyRects([NSNumber(value: 1)]) == nil)
        #expect(DisplayCaptureSession.dirtyRects([rect.dictionaryRepresentation, "?"]) == nil)
    }

    private static func datagrams(_ frame: EncodedVideoFrame) throws -> [Data] {
        try VideoFragmenter.fragment(frame.serialized(), streamID: 1, frameSequence: frame.sequence,
                                     maximumDatagramSize: 64)
    }

    private static func encodedFrames(count: Int, keyframes: Bool) async throws -> [EncodedVideoFrame] {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, attributes, &buffer)
        let pixels = try #require(buffer)
        let frames = Frames()
        let encoder = HEVCEncoder(configuration: .init(averageBitRate: 6_000_000)) { frames.append($0.frame) }
        defer { encoder.invalidate() }
        for index in 0..<count {
            if keyframes { encoder.requestKeyframe() }
            encoder.encode(CapturedFrame(pixelBuffer: pixels, captureTimeNanos: HostClock.nowNanos(),
                                         deliveredTimeNanos: HostClock.nowNanos(),
                                         pointSize: CGSize(width: 320, height: 180), scale: 2))
            for _ in 0..<200 where frames.values.count <= index { try await Task.sleep(for: .milliseconds(5)) }
        }
        let values = frames.values
        try #require(values.count == count)
        return values
    }
}

private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[Data]] = []
    func append(_ value: [Data]) { lock.withLock { stored.append(value) } }
    var values: [[Data]] { lock.withLock { stored } }
}

private final class Frames: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [EncodedVideoFrame] = []
    func append(_ value: EncodedVideoFrame) { lock.withLock { stored.append(value) } }
    var values: [EncodedVideoFrame] { lock.withLock { stored } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() { lock.withLock { stored += 1 } }
    var value: Int { lock.withLock { stored } }
}
