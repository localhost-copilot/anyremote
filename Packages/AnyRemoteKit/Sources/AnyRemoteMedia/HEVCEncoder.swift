import AnyRemoteWire
import CoreMedia
import Foundation
import OSLog
import VideoToolbox

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "Encoder")

/// Low-latency HEVC encoder for one window stream (or one strip of a display, see `TiledEncoder`).
///
/// Feeding `444f` buffers makes the Apple Silicon hardware encoder emit HEVC
/// RExt 4:4:4 (profile_idc 4). Do not enable
/// `kVTVideoEncoderSpecification_EnableLowLatencyRateControl`: on macOS 27 it
/// selects a path that silently downgrades to 4:2:0.
///
/// `RealTime` stays off and speed is put before quality. In real-time mode
/// VT runs the engine just fast enough for the expected rate, so every frame
/// took ~9–12 ms however small: a 3840×528 strip 11.6 ms, the same as a
/// whole 4K frame. Without it, time follows the pixels. Measured on M6:
/// strip 11.6 → 3.7 ms, four strips at once 8.7 → 7.8 ms, 4K frame
/// 9.9 → 8.7 ms with PSNR 45.4 → 46.4 dB (about 13% more bits than asked
/// for). `RealTime` off alone encodes best (53.5 dB) but slowest (14.5 ms).
///
/// A watchdog gives up on a session whose frame hasn't come back after
/// `hangAfter`: with one frame in flight, a hardware encoder that stops
/// answering would otherwise freeze the stream for good. Sill saw both
/// causes: the engine wedged system-wide for hours, and another process's
/// higher-priority session (the iOS Simulator's recorder) holding it for
/// seconds. The first hang gets a fresh hardware session, which is enough for
/// the second cause; a fresh one that hangs too moves the stream to the
/// software encoder (4:2:0, ~20 ms a frame at 1800×1200 on M6) and the
/// hardware is tried again after `softwareRetryAfter`.
public final class HEVCEncoder: @unchecked Sendable {
    public enum ChromaFormat: Sendable {
        case yuv444, yuv420

        var pixelFormat: OSType {
            switch self {
            case .yuv444: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
            case .yuv420: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            }
        }
    }

    public struct Configuration: Sendable {
        public var averageBitRate: Int
        /// Capture cadence.
        public var expectedFrameRate: Int
        /// Frame rate VideoToolbox is told to sustain. In real-time mode VT
        /// lowers encoder clocks until a frame takes about 1/rate, so this is
        /// effectively a per-frame latency budget, not a throughput hint.
        public var encoderPacingFrameRate: Int
        /// VideoToolbox real-time mode (off: see the type's notes).
        public var realTime: Bool
        /// Chroma sampling for opaque frames. Alpha streams always take BGRA.
        public var chroma: ChromaFormat
        /// HEVC with a premultiplied alpha layer from BGRA input (4:2:0).
        /// Used for child windows (menus, popovers) whose corners are clear.
        public var alpha: Bool

        public init(averageBitRate: Int = 40_000_000, expectedFrameRate: Int = 60,
                    encoderPacingFrameRate: Int = 120, realTime: Bool = false,
                    chroma: ChromaFormat = .yuv444, alpha: Bool = false) {
            self.averageBitRate = averageBitRate
            self.expectedFrameRate = expectedFrameRate
            self.encoderPacingFrameRate = encoderPacingFrameRate
            self.realTime = realTime
            self.chroma = chroma
            self.alpha = alpha
        }
    }

    public struct Output: Sendable {
        public let frame: EncodedVideoFrame
        public let capturedTimeNanos: UInt64
        public let deliveredTimeNanos: UInt64
        public let submittedTimeNanos: UInt64
        public let encodedTimeNanos: UInt64
    }

    private let configuration: Configuration
    private let output: @Sendable (Output) -> Void
    /// Owns the session and admission state. Encoder output also hops here,
    /// so no lock is needed and VT is never re-entered from its own callback.
    private let queue = DispatchQueue(label: "anyremote.encode", qos: .userInteractive)
    private let keyframeLock = NSLock()
    private var keyframeRequested = true
    /// Guarded by `keyframeLock`: no viewer-asked keyframe before this, and
    /// whether the keyframe due was granted to one (only those space the
    /// next: a viewer that just opened the stream missed its first keyframe
    /// and asks at once).
    private var recoveryAllowedNanos: UInt64 = 0
    private var recoveryGranted = false
    static let minimumRecoverySpacing: UInt64 = 250_000_000
    /// Encoders whose output shares the link with this one's (the strips of a
    /// desktop): the link carries this one's keyframe at all their rates
    /// together. Timing the spacing at one strip's share held a strip's
    /// recovery back four times too long, seconds on a slow link.
    private let linkShare: Int
    /// The recovery keyframes of every encoder on the link, so those of
    /// several strips together don't overflow it.
    private let keyframeLink: KeyframeLink

    // Queue-confined.
    private var session: VTCompressionSession?
    private var sessionSize: (width: Int, height: Int) = (0, 0)
    private var inFlight = false
    private var pending: (frame: CapturedFrame, finished: Finished?)?
    private var cadence: EncodeCadence
    /// The frame inside the encoder, sent again if the session is given up on
    /// and nothing newer waits (a still window would otherwise stay stale).
    private var inFlightFrame: CapturedFrame?
    private var inFlightFinished: Finished?
    private var nextSequence: UInt32 = 0
    private var averageBitRate: Int
    /// Bumped whenever a session is dropped, so an abandoned session's late
    /// output is ignored rather than completing the current frame.
    private var generation = 0
    /// Counts submitted frames, for the watchdog to tell one frame from the next.
    private var submissions = 0
    /// Hangs since the last frame that came back.
    private var consecutiveHangs = 0
    /// When the stream moved to the software encoder; nil on hardware.
    private var softwareSince: UInt64?
    /// TEST ONLY: the next this many frames never come back, as from a hung encoder.
    var testWithheldOutputs = 0

    static let hangAfter: TimeInterval = 1
    static let softwareRetryAfter: UInt64 = 30_000_000_000

    public convenience init(configuration: Configuration = .init(), output: @escaping @Sendable (Output) -> Void) {
        self.init(configuration: configuration, link: KeyframeLink(), linkShare: 1, output: output)
    }

    /// - Parameters:
    ///   - link: shared by the encoders whose output crosses the same link.
    ///   - linkShare: how many of them there are, each at this one's rate.
    init(configuration: Configuration, link: KeyframeLink, linkShare: Int,
         output: @escaping @Sendable (Output) -> Void) {
        self.configuration = configuration
        self.keyframeLink = link
        self.linkShare = max(1, linkShare)
        self.averageBitRate = configuration.averageBitRate
        self.cadence = EncodeCadence(frameRate: configuration.expectedFrameRate)
        self.output = output
    }

    /// Thread-safe. Applies to the running session and later ones.
    public func setAverageBitRate(_ bitRate: Int) {
        queue.async { [self] in
            guard bitRate != averageBitRate else { return }
            averageBitRate = bitRate
            if let session {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                     value: bitRate as CFNumber)
            }
        }
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    /// Thread-safe. The next submitted frame is encoded as an IDR.
    public func requestKeyframe() {
        keyframeLock.lock()
        keyframeRequested = true
        keyframeLock.unlock()
    }

    /// Thread-safe. A keyframe a viewer asks for after loss: granted unless
    /// the last keyframe may still be on its way. Under loss each lost frame
    /// asked for one, and on a link narrower than the stream a 4K keyframe
    /// overflowed the queue by itself, which lost more and asked for more: at
    /// a 6 Mbps floor through 15 Mbit/s, 4–9 keyframes and ~60 lost frames a
    /// second, ~540 ms behind, for as long as the link stayed narrow. So the
    /// next one waits until the link has carried the ones viewers asked for
    /// (`KeyframeLink`), and at least `minimumRecoverySpacing` after this
    /// encoder's last; the viewer asks
    /// again every 100 ms while it waits, so a lost one is replaced soon after.
    /// Returns whether a keyframe is now due.
    @discardableResult
    public func requestRecoveryKeyframe() -> Bool {
        keyframeLock.lock()
        defer { keyframeLock.unlock() }
        if keyframeRequested { return true }
        let now = HostClock.nowNanos()
        guard now >= recoveryAllowedNanos, keyframeLink.allows(now: now) else { return false }
        keyframeRequested = true
        recoveryGranted = true
        // Until the keyframe is out and its size known.
        recoveryAllowedNanos = now + Self.minimumRecoverySpacing
        return true
    }

    /// Thread-safe. A keyframe was asked for and not yet started.
    public var keyframeDue: Bool {
        keyframeLock.lock()
        defer { keyframeLock.unlock() }
        return keyframeRequested
    }

    private func takeKeyframeRequest() -> Bool {
        keyframeLock.lock()
        defer { keyframeLock.unlock() }
        let requested = keyframeRequested
        keyframeRequested = false
        return requested
    }

    /// Thread-safe. Waits for the in-flight frame and releases the session.
    public func invalidate() {
        queue.sync {
            pending?.finished?(false)
            pending = nil
            inFlightFinished?(false)
            inFlightFinished = nil
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            session = nil
            inFlight = false
            inFlightFrame = nil
            generation += 1
        }
    }

    /// Thread-safe. The stream is on the software encoder after hangs.
    var usesSoftwareEncoder: Bool {
        queue.sync { softwareSince != nil }
    }

    /// TEST ONLY. Thread-safe.
    func withholdOutputs(_ count: Int) {
        queue.sync { testWithheldOutputs = count }
    }

    /// Called once per frame handed to `encode`, on the encoder's queue, when
    /// the frame leaves the encoder: true once it was sent to `output`, false
    /// when it was replaced by a newer one, dropped or failed.
    public typealias Finished = @Sendable (_ sent: Bool) -> Void

    /// Thread-safe. Latest wins: while a frame is encoding, newer captures
    /// replace each other instead of queueing. Queueing behind a busy
    /// hardware encoder adds a whole frame interval of latency per frame.
    public func encode(_ captured: CapturedFrame, finished: Finished? = nil) {
        queue.async { [self] in
            pending?.finished?(false)
            pending = (captured, finished)
            submitPending()
        }
    }

    func setCaptureFrameRate(_ frameRate: Int) {
        queue.async { [self] in
            cadence.frameRate = frameRate
            submitPending()
        }
    }

    private func submitPending() {
        guard !inFlight, let next = pending else { return }
        if cadence.wait(on: queue, retry: { [weak self] in self?.submitPending() }) { return }
        pending = nil
        submit(next.frame, finished: next.finished)
    }

    private func completeInFlight(sent: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        inFlight = false
        inFlightFrame = nil
        let finished = inFlightFinished
        inFlightFinished = nil
        finished?(sent)
        submitPending()
    }

    private func submit(_ captured: CapturedFrame, finished: Finished?) {
        let width = CVPixelBufferGetWidth(captured.pixelBuffer)
        let height = CVPixelBufferGetHeight(captured.pixelBuffer)
        guard width <= Int(UInt16.max), height <= Int(UInt16.max) else { finished?(false); return }
        if let since = softwareSince, HostClock.nowNanos() - since >= Self.softwareRetryAfter, let old = session {
            // Try the hardware again; one more hang sends the stream back.
            log.notice("encoder: trying the hardware encoder again")
            softwareSince = nil
            consecutiveHangs = 1
            session = nil
            generation += 1
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
        if session == nil || sessionSize != (width, height) {
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            session = nil
            guard let created = makeSession(width: width, height: height) else { finished?(false); return }
            session = created
            sessionSize = (width, height)
            requestKeyframe()
        }
        guard let session else { finished?(false); return }

        let forcesKeyframe = takeKeyframeRequest()
        let properties: CFDictionary? = forcesKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let scale = UInt8(clamping: Int(captured.scale.rounded()))
        let pts = CMTime(value: CMTimeValue(captured.captureTimeNanos), timescale: 1_000_000_000)

        inFlight = true
        inFlightFrame = captured
        inFlightFinished = finished
        submissions &+= 1
        let submission = submissions
        let sessionGeneration = generation
        let withheld = testWithheldOutputs > 0
        if withheld { testWithheldOutputs -= 1 }
        queue.asyncAfter(deadline: .now() + Self.hangAfter) { [weak self] in
            self?.giveUpIfHung(submission: submission)
        }
        let submittedTime = HostClock.nowNanos()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: captured.pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            let encodedTime = HostClock.nowNanos()
            guard let self else { return }
            let box = SampleBufferBox(buffer: sampleBuffer)
            self.queue.async {
                guard sessionGeneration == self.generation, !withheld else { return }
                self.consecutiveHangs = 0
                guard status == noErr else {
                    log.error("encode failed: \(status)")
                    self.requestKeyframe()
                    return self.completeInFlight(sent: false)
                }
                // A nil buffer with noErr is an encoder-side drop; references
                // stay valid. A dropped keyframe is still owed, or the frame
                // sent again in its place would be one the viewer can't decode.
                guard let sampleBuffer = box.buffer else {
                    if forcesKeyframe { self.requestKeyframe() }
                    return self.completeInFlight(sent: false)
                }
                let sent = self.emit(sampleBuffer, captured: captured, width: width, height: height,
                                     scale: scale, submittedTime: submittedTime, encodedTime: encodedTime)
                self.completeInFlight(sent: sent)
            }
        }
        if status != noErr {
            log.error("encode submit failed: \(status)")
            requestKeyframe()
            inFlight = false
            inFlightFrame = nil
            inFlightFinished = nil
            finished?(false)
        }
    }

    /// The watchdog: the frame `submission` is still inside the encoder
    /// `hangAfter` later. The session is let go without waiting for it
    /// (completing or invalidating a hung session can block), and the next
    /// frame starts a new one with a keyframe.
    private func giveUpIfHung(submission: Int) {
        guard inFlight, submission == submissions, let hung = session else { return }
        consecutiveHangs += 1
        let toSoftware = softwareSince == nil && consecutiveHangs >= 2
        log.error("encoder \(self.sessionSize.width)x\(self.sessionSize.height) returned nothing for \(Int(Self.hangAfter * 1000)) ms (hang \(self.consecutiveHangs)): \(toSoftware ? "switching to the software encoder" : "starting a new session", privacy: .public)")
        if toSoftware { softwareSince = HostClock.nowNanos() }
        session = nil
        generation += 1
        inFlight = false
        DispatchQueue.global(qos: .utility).async { VTCompressionSessionInvalidate(hung) }
        requestKeyframe()
        // The hung frame goes again (with its own completion) unless a newer one waits.
        let hungFinished = inFlightFinished
        let next = pending ?? inFlightFrame.map { ($0, hungFinished) }
        if pending != nil { hungFinished?(false) }
        pending = next
        inFlightFrame = nil
        inFlightFinished = nil
        submitPending()
    }

    private func makeSession(width: Int, height: Int) -> VTCompressionSession? {
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: softwareSince == nil,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: configuration.alpha ? kCMVideoCodecType_HEVCWithAlpha : kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            log.error("VTCompressionSessionCreate failed: \(status)")
            return nil
        }
        if configuration.chroma == .yuv420, !configuration.alpha {
            let status = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel,
                                              value: kVTProfileLevel_HEVC_Main_AutoLevel)
            guard status == noErr else {
                log.error("HEVC Main profile unavailable: \(status)")
                VTCompressionSessionInvalidate(created)
                return nil
            }
        }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: configuration.realTime,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: !configuration.realTime,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: averageBitRate,
            kVTCompressionPropertyKey_ExpectedFrameRate: configuration.encoderPacingFrameRate,
            // Keyframes are produced on demand (start, resize, loss).
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0,
            // No color tagging properties: each one adds ~2.5 ms per 4K frame
            // (measured on M6). The capture buffers' attachments are used.
        ]
        for (key, value) in properties {
            let result = VTSessionSetProperty(created, key: key, value: value as CFTypeRef)
            if result != noErr { log.info("encoder property \(key as String, privacy: .public) unsupported: \(result)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
        log.info("encoder session \(width)x\(height)\(self.softwareSince == nil ? "" : " (software)", privacy: .public)")
        return created
    }

    private func emit(
        _ sampleBuffer: CMSampleBuffer, captured: CapturedFrame, width: Int, height: Int,
        scale: UInt8, submittedTime: UInt64, encodedTime: UInt64
    ) -> Bool {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return false }
        let isKeyframe = Self.isKeyframe(sampleBuffer)

        var parameterSets: [Data] = []
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            parameterSets = Self.parameterSets(of: format)
        }

        let length = CMBlockBufferGetDataLength(dataBuffer)
        if isKeyframe {
            let linkRate = Double(max(averageBitRate, 1)) * Double(linkShare)
            let crossing = UInt64(Double(length * 8) / linkRate * 1e9)
            keyframeLock.lock()
            if recoveryGranted, !keyframeRequested {
                let now = HostClock.nowNanos()
                recoveryAllowedNanos = now + Self.minimumRecoverySpacing
                keyframeLink.sent(crossing: crossing, now: now)
                recoveryGranted = false
            }
            keyframeLock.unlock()
        }
        var payload = Data(count: length)
        let copyStatus = payload.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copyStatus == noErr else { return false }

        let sequence = nextSequence
        nextSequence &+= 1

        output(Output(
            frame: EncodedVideoFrame(
                sequence: sequence,
                captureTimeNanos: captured.captureTimeNanos,
                flags: EncodedVideoFrame.Flags(isKeyframe ? [.keyframe] : [])
                    .union(configuration.alpha ? [.alpha] : []),
                pixelWidth: UInt16(width),
                pixelHeight: UInt16(height),
                scale: scale,
                parameterSets: parameterSets,
                lengthPrefixedNALUnits: payload,
                captureLeadMicros: UInt16(clamping: (captured.captureTimeNanos
                    - min(captured.captureTimeNanos, captured.deliveredTimeNanos)) / 1000),
                tile: captured.tile
            ),
            capturedTimeNanos: captured.captureTimeNanos,
            deliveredTimeNanos: captured.deliveredTimeNanos,
            submittedTimeNanos: submittedTime,
            encodedTimeNanos: encodedTime
        ))
        return true
    }

    static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }

    static func parameterSets(of format: CMFormatDescription) -> [Data] {
        var count = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        ) == noErr else { return [] }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}

private struct SampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer?
}

/// When the link a stream crosses (shared by a desktop's strips) is ready
/// for another keyframe a viewer asks for: once it has carried those sent so
/// far, at the stream's rate. So those keyframes take at most the stream's
/// rate again, however many strips lose at once (a link with twice the
/// floor rate still carries both), while one strip, whose keyframe is a
/// quarter of the picture, recovers sooner than a whole picture would.
///
/// Measured on a loopback desktop with random loss (docs/performance.md):
/// waiting twice the crossing time, as one picture did before, left strips
/// stale for seconds at 0.5% loss, since every moving strip then loses a
/// frame several times a second; spacing each strip on its own let the four
/// together send keyframes faster than the link carries.
final class KeyframeLink: @unchecked Sendable {
    private let lock = NSLock()
    private var busyUntil: UInt64 = 0

    func allows(now: UInt64) -> Bool {
        lock.withLock { now >= busyUntil }
    }

    /// A keyframe a viewer asked for went out; it takes `crossing` to cross.
    func sent(crossing: UInt64, now: UInt64) {
        lock.withLock { busyUntil = max(now, busyUntil) + crossing }
    }
}
