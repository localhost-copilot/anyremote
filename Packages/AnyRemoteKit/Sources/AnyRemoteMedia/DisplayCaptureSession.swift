import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import OSLog
@preconcurrency import ScreenCaptureKit

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "Capture")

/// Something that delivers `CapturedFrame`s for one stream.
public protocol FrameCapturing: AnyObject, Sendable {
    var onStop: (@Sendable (Error?) -> Void)? { get set }
    func start() async throws
    func stop() async
    /// Captures up to this many frames a second from now on.
    func setFrameRate(_ frameRate: Int)
}

extension WindowCaptureSession: FrameCapturing {}

/// Captures a whole display (the full desktop) at its native pixel size, in
/// the encoder's pixel format, without the cursor:
/// the viewer draws the host's cursor locally.
///
/// SCK only delivers a frame when something on the display changed, so an
/// idle desktop costs nothing. When the display's mode changes (another
/// resolution, a different scale), `displayChanged` reconfigures the buffer
/// size; frames of the old size are dropped meanwhile.
public final class DisplayCaptureSession: NSObject, FrameCapturing, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let idLock = NSLock()
    private var currentDisplayID: CGDirectDisplayID
    /// The display being captured; `switchDisplay(to:)` changes it.
    public var displayID: CGDirectDisplayID {
        idLock.lock(); defer { idLock.unlock() }
        return currentDisplayID
    }
    private let queue = DispatchQueue(label: "anyremote.capture.display", qos: .userInteractive)
    private let handler: @Sendable (CapturedFrame) -> Void
    private let excludedProcessID: pid_t?
    private let pixelFormat: OSType
    private let exceptedWindowIDs: Set<CGWindowID>
    private var stream: SCStream?

    // Queue-confined.
    private var startAttempt: ScreenCapture.StartAttempt?
    private var configuredPixelSize: (width: Int, height: Int) = (0, 0)
    private var frameRate: Int
    /// The rate the running capture was configured with.
    private var configuredFrameRate = 0
    private var scale: CGFloat = 1
    private var reconfiguring = false
    private var pending: (points: CGSize, scale: CGFloat)?

    public var onStop: (@Sendable (Error?) -> Void)?

    /// - Parameter excludingProcessID: an app whose windows are left out of
    ///   the picture, including ones it opens later (for development: the
    ///   viewer itself, when it shows this same Mac).
    public init(displayID: CGDirectDisplayID, frameRate: Int = 60, chroma: HEVCEncoder.ChromaFormat = .yuv444,
                excludingProcessID: pid_t? = nil,
                exceptingWindowIDs: Set<CGWindowID> = [],
                handler: @escaping @Sendable (CapturedFrame) -> Void) {
        self.exceptedWindowIDs = exceptingWindowIDs
        self.currentDisplayID = displayID
        self.frameRate = frameRate
        self.pixelFormat = chroma.pixelFormat
        self.excludedProcessID = excludingProcessID
        self.handler = handler
        super.init()
    }

    public func start() async throws {
        try await ScreenCapture.retryStart("display \(displayID)", reset: { await stop() }) {
            try await startDisplay()
        }
    }

    private func startDisplay() async throws {
        let displayID = displayID
        var content = try await ScreenCapture.shareableContent(excludingDesktopWindows: false)
        // A display that just appeared (dynamic resolution) takes a moment to be listed.
        for _ in 0..<20 where !content.displays.contains(where: { $0.displayID == displayID }) {
            try await Task.sleep(for: .milliseconds(100))
            content = try await ScreenCapture.shareableContent(excludingDesktopWindows: false)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw SCStreamError(.noDisplayList)
        }
        let excluded = content.applications.filter { $0.processID == excludedProcessID }
        let filter = SCContentFilter(display: display, excludingApplications: excluded,
                                     exceptingWindows: content.windows.filter { exceptedWindowIDs.contains($0.windowID) })
        let scale = CGFloat(filter.pointPixelScale)
        let size = WindowCaptureSession.pixelSize(points: display.frame.size, scale: scale)
        let configuration = queue.sync {
            configuredFrameRate = frameRate
            return makeConfiguration(width: size.width, height: size.height)
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await ScreenCapture.start(stream, on: queue) { attempt in
            configuredPixelSize = size
            self.scale = scale
            self.stream = stream
            startAttempt = attempt
        }
        log.info("display capture started display=\(self.displayID) size=\(size.width)x\(size.height) @\(scale)x")
    }

    public func stop() async {
        let stream = queue.sync { () -> SCStream? in
            let current = self.stream
            self.stream = nil
            startAttempt?.fail(CancellationError())
            startAttempt = nil
            reconfiguring = false
            pending = nil
            return current
        }
        if let stream { await ScreenCapture.stop(stream) }
    }

    /// Captures another display from now on (same stream, new picture).
    public func switchDisplay(to displayID: CGDirectDisplayID) async throws {
        await stop()
        idLock.withLock { currentDisplayID = displayID }
        try await start()
    }

    /// The display now has this size (points) and backing scale.
    public func displayChanged(pointSize: CGSize, scale: CGFloat) {
        queue.async { [self] in
            guard !reconfiguring else {
                pending = (pointSize, scale)
                return
            }
            reconfigure(pointSize: pointSize, scale: scale)
        }
    }

    /// Captures up to `frameRate` frames a second from now on.
    public func setFrameRate(_ frameRate: Int) {
        queue.async { [self] in
            guard frameRate != self.frameRate else { return }
            self.frameRate = frameRate
            // Otherwise picked up once the reconfigure in flight is done.
            if !reconfiguring { apply(size: configuredPixelSize, scale: scale) }
        }
    }

    /// Queue-confined.
    private func reconfigure(pointSize: CGSize, scale: CGFloat) {
        apply(size: WindowCaptureSession.pixelSize(points: pointSize, scale: scale), scale: scale)
    }

    /// Queue-confined.
    private func apply(size: (width: Int, height: Int), scale: CGFloat) {
        guard let stream, size != configuredPixelSize || frameRate != configuredFrameRate else { return }
        reconfiguring = true
        let frameRate = frameRate
        let configuration = makeConfiguration(width: size.width, height: size.height)
        ScreenCapture.update(stream, configuration: configuration) { [weak self, weak stream] error in
            guard let self, let stream else { return }
            self.queue.async {
                guard stream === self.stream else { return }
                self.reconfiguring = false
                if let error = error as? ScreenCapture.Failure {
                    self.captureFailed(stream, error: error)
                    return
                }
                if let error {
                    log.error("display capture reconfigure failed: \(error.localizedDescription, privacy: .public)")
                } else {
                    self.configuredPixelSize = size
                    self.configuredFrameRate = frameRate
                    self.scale = scale
                    log.info("display capture now \(size.width)x\(size.height) @\(scale)x \(frameRate) fps")
                }
                if let pending = self.pending {
                    self.pending = nil
                    self.reconfigure(pointSize: pending.points, scale: pending.scale)
                } else if self.frameRate != self.configuredFrameRate {
                    self.apply(size: self.configuredPixelSize, scale: self.scale)
                }
            }
        }
    }

    /// Queue-confined (reads the frame rate).
    private func makeConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = pixelFormat
        configuration.colorSpaceName = CGColorSpace.displayP3
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // 1.5x the cadence: at exactly the refresh period SCK skips frames whose
        // timestamps arrive a little early (measured: ~50 of 60 delivered).
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate * 3 / 2))
        configuration.queueDepth = 4
        configuration.showsCursor = false
        configuration.scalesToFit = false
        configuration.capturesAudio = false
        return configuration
    }

    // MARK: SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream,
              let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]])?.first,
              let statusValue = attachments[.status] as? Int,
              SCFrameStatus(rawValue: statusValue) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetWidth(pixelBuffer) == configuredPixelSize.width,
              CVPixelBufferGetHeight(pixelBuffer) == configuredPixelSize.height
        else { return }
        startAttempt?.receivedFrame()
        handler(CapturedFrame(
            pixelBuffer: pixelBuffer,
            captureTimeNanos: WindowCaptureSession.displayTime(of: sampleBuffer),
            deliveredTimeNanos: HostClock.nowNanos(),
            pointSize: CGSize(width: CGFloat(configuredPixelSize.width) / scale,
                              height: CGFloat(configuredPixelSize.height) / scale),
            scale: scale,
            dirtyRects: Self.dirtyRects(attachments[.dirtyRects])
        ))
    }

    /// The changed rects (pixels) of a frame, or nil when they aren't known,
    /// which sends every strip: treating missing or unreadable rects as
    /// "nothing changed" left a strip stale until it changed again. macOS
    /// attaches dictionaries, though the header documents `NSValue`s.
    static func dirtyRects(_ attachment: Any?) -> [CGRect]? {
        guard let items = attachment as? [Any] else { return nil }
        let rectType = NSValue(rect: .zero).objCType
        var rects: [CGRect] = []
        rects.reserveCapacity(items.count)
        for item in items {
            if let dictionary = item as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) {
                rects.append(rect)
            } else if let value = item as? NSValue, !(item is NSNumber),
                      strcmp(value.objCType, rectType) == 0 {
                rects.append(value.rectValue)
            } else {
                return nil
            }
        }
        return rects
    }

    // MARK: SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { [self] in captureFailed(stream, error: error) }
    }

    /// Queue-confined.
    private func captureFailed(_ stream: SCStream, error: Error) {
        guard stream === self.stream else { return }
        log.error("display capture stopped display=\(self.displayID): \(error.localizedDescription, privacy: .public)")
        if startAttempt?.fail(error) != true { onStop?(error) }
    }
}
