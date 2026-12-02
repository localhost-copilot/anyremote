import Foundation

/// Sends a stream's last frame once more when nothing follows it, so a
/// viewer that lost it finds out.
///
/// A viewer only learns a frame was lost when a later one of the same stream
/// arrives, and the host sends nothing while a picture doesn't change. So
/// the last frame before a pause (the last letter typed, the end of a scroll,
/// one desktop strip's final update while the others went on) could be lost
/// with nothing to tell: that part of the picture stayed stale until it next
/// changed.
///
/// `delay` after a stream's last frame, with none after it, the frame goes
/// again. A small one goes whole: a viewer that has it ignores the copy
/// (`VideoReassembler` takes each sequence once), and one that lost it, or
/// some of its fragments, completes it without waiting for a keyframe. A
/// large one (a keyframe) sends only its last fragment, so a viewer that
/// lost all of it holds a part and asks for a keyframe
/// (`WindowStreamReceiver`), without doubling the burst that may have
/// overflowed the link. Nothing changes for a moving picture, whose next
/// frame comes first, so this adds no delay.
final class TrailingFrameResend: @unchecked Sendable {
    static let delay: DispatchTimeInterval = .milliseconds(60)
    private let delay: DispatchTimeInterval
    /// Frames of at most this many datagrams go again whole.
    static let wholeFrameDatagrams = 16

    private let queue = DispatchQueue(label: "anyremote.resend", qos: .userInitiated)
    private let send: @Sendable ([Data]) -> Void
    private let lock = NSLock()
    /// Under `lock`: per stream, the last frame's datagrams and its number.
    private var latest: [UInt16: (number: UInt64, datagrams: [Data])] = [:]
    private var sent: UInt64 = 0
    private var cancelled = false

    /// - Parameter delay: tests only; streams use `TrailingFrameResend.delay`.
    init(delay: DispatchTimeInterval = TrailingFrameResend.delay, send: @escaping @Sendable ([Data]) -> Void) {
        self.delay = delay
        self.send = send
    }

    /// Thread-safe. `datagrams` (one frame of `streamID`) were just sent.
    func sent(_ datagrams: [Data], streamID: UInt16) {
        guard !datagrams.isEmpty else { return }
        let again = datagrams.count <= Self.wholeFrameDatagrams ? datagrams : [datagrams[datagrams.count - 1]]
        lock.lock()
        sent &+= 1
        let number = sent
        latest[streamID] = (number, again)
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.resend(streamID: streamID, ifStill: number)
        }
    }

    /// Thread-safe. Nothing more goes out.
    func cancel() {
        lock.lock()
        cancelled = true
        latest = [:]
        lock.unlock()
    }

    private func resend(streamID: UInt16, ifStill number: UInt64) {
        lock.lock()
        guard !cancelled, let last = latest[streamID], last.number == number else { return lock.unlock() }
        latest[streamID] = nil
        lock.unlock()
        send(last.datagrams)
    }
}
