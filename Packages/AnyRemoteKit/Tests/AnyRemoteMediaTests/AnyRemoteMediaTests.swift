import AnyRemoteWire
import CoreVideo
import Foundation
import Testing
@testable import AnyRemoteMedia

@Suite struct CaptureGeometryTests {
    @Test func unscaledWindowKeepsContentSize() {
        let size = WindowCaptureSession.windowPointSize(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 532), contentScale: 1)
        #expect(size == CGSize(width: 600, height: 532))
    }

    /// Observed on macOS 27: a 600×532 window grown to 700×560 is reported as
    /// contentRect 600×480 at contentScale 0.857 until the stream is reconfigured.
    @Test func grownWindowIsRecoveredFromContentScale() {
        let size = WindowCaptureSession.windowPointSize(
            contentRect: CGRect(x: 0, y: 0, width: 600.0000059604645, height: 480.0000047683716),
            contentScale: 0.8571428656578064)
        let pixels = WindowCaptureSession.pixelSize(points: size, scale: 2)
        #expect(pixels == (1400, 1120))
    }

    @Test func pixelSizeIsEven() {
        #expect(WindowCaptureSession.pixelSize(points: CGSize(width: 100.75, height: 50.25), scale: 2) == (202, 100))
        #expect(WindowCaptureSession.pixelSize(points: CGSize(width: 333, height: 201), scale: 1) == (332, 200))
    }
}

/// Real VideoToolbox round trip. Guards the property that makes text sharp:
/// chroma survives at full resolution (HEVC RExt 4:4:4), which 4:2:0 would
/// average away.
@Suite(.serialized) struct HEVCRoundTripTests {
    private static let width = 640
    private static let height = 360

    private static func makeAlternatingChromaFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        #expect(CVPixelBufferCreate(nil, width, height, WindowCaptureSession.pixelFormat, attributes, &buffer) == kCVReturnSuccess)
        let frame = try #require(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(frame, 1)!.assumingMemoryBound(to: UInt8.self)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        for y in 0..<height {
            for x in 0..<width {
                luma[y * lumaStride + x] = 128
                // Cb/Cr alternate every column: red/blue stripes one pixel wide.
                let high: UInt8 = 200, low: UInt8 = 56
                chroma[y * chromaStride + x * 2] = x.isMultiple(of: 2) ? high : low
                chroma[y * chromaStride + x * 2 + 1] = x.isMultiple(of: 2) ? low : high
            }
        }
        return frame
    }

    @Test func preservesFullResolutionChroma() async throws {
        let source = try Self.makeAlternatingChromaFrame()
        let decoded = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DecodedFrame, Error>) in
            let once = Once()
            let decoder = HEVCDecoder { frame in
                if once.claim() { continuation.resume(returning: frame) }
            }
            let encoder = HEVCEncoder(configuration: .init(averageBitRate: 80_000_000)) { output in
                // Exercise the wire format too.
                guard let bytes = try? output.frame.serialized(),
                      let parsed = try? EncodedVideoFrame(serialized: bytes) else { return }
                decoder.decode(parsed, receivedTimeNanos: HostClock.nowNanos())
            }
            let now = HostClock.nowNanos()
            for index in 0..<3 {
                encoder.encode(CapturedFrame(
                    pixelBuffer: source, captureTimeNanos: now + UInt64(index) * 16_000_000,
                    deliveredTimeNanos: now, pointSize: CGSize(width: Self.width / 2, height: Self.height / 2), scale: 2))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if once.claim() { continuation.resume(throwing: CancellationError()) }
                withExtendedLifetime((encoder, decoder)) {}
            }
        }

        #expect(CVPixelBufferGetPixelFormatType(decoded.pixelBuffer) == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)
        #expect(decoded.pixelWidth == Self.width)
        #expect(decoded.pixelHeight == Self.height)
        #expect(decoded.scale == 2)

        CVPixelBufferLockBaseAddress(decoded.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(decoded.pixelBuffer, .readOnly) }
        let chroma = CVPixelBufferGetBaseAddressOfPlane(decoded.pixelBuffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(decoded.pixelBuffer, 1)
        // Mean absolute Cb difference between neighbouring columns. 4:4:4
        // keeps the ~144-level stripes; 4:2:0 subsampling flattens them to ~0.
        var total = 0
        var samples = 0
        for y in stride(from: 8, to: Self.height - 8, by: 8) {
            for x in stride(from: 8, to: Self.width - 8, by: 2) {
                total += abs(Int(chroma[y * rowBytes + x * 2]) - Int(chroma[y * rowBytes + (x + 1) * 2]))
                samples += 1
            }
        }
        let meanDifference = Double(total) / Double(samples)
        #expect(meanDifference > 100, "chroma stripes lost: mean neighbour difference \(meanDifference)")
    }

    /// A frame that never comes back (a hung or preempted hardware encoder)
    /// must not freeze the stream: the watchdog starts a new session and sends
    /// the stuck frame again as a keyframe, with no newer frame to push it.
    @Test(arguments: [1, 2]) func recoversFromAHungEncoder(hangs: Int) async throws {
        let source = try Self.makeAlternatingChromaFrame()
        let box = EncoderBox()
        let (keyframe, elapsed) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(Bool, TimeInterval), Error>) in
            let once = Once()
            let start = Date()
            let encoder = HEVCEncoder(configuration: .init(averageBitRate: 20_000_000)) { output in
                guard once.claim() else { return }
                continuation.resume(returning: (output.frame.isKeyframe, Date().timeIntervalSince(start)))
            }
            box.encoder = encoder
            encoder.withholdOutputs(hangs)
            encoder.encode(CapturedFrame(
                pixelBuffer: source, captureTimeNanos: HostClock.nowNanos(), deliveredTimeNanos: HostClock.nowNanos(),
                pointSize: CGSize(width: Self.width / 2, height: Self.height / 2), scale: 2))
            DispatchQueue.global().asyncAfter(deadline: .now() + HEVCEncoder.hangAfter * Double(hangs) + 3) {
                if once.claim() { continuation.resume(throwing: CancellationError()) }
            }
        }
        let software = try #require(box.encoder).usesSoftwareEncoder
        #expect(keyframe)
        #expect(elapsed >= HEVCEncoder.hangAfter * Double(hangs))
        // One hang gets a fresh hardware session; a second in a row, the software encoder.
        #expect(software == (hangs >= 2))
    }
}

/// Keyframes a viewer asks for after loss are spaced, so that on a narrow
/// link a keyframe that overflows it doesn't ask for the next one at once.
@Suite(.serialized) struct RecoveryKeyframeTests {
    private static func frame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, attributes, &buffer)
        return try #require(buffer)
    }

    /// Encodes one frame and waits for it; returns whether it was a keyframe.
    private static func encodeOne(_ encoder: HEVCEncoder, _ outputs: Outputs, _ buffer: CVPixelBuffer) async throws -> Bool {
        let before = outputs.count
        encoder.encode(CapturedFrame(pixelBuffer: buffer, captureTimeNanos: HostClock.nowNanos(),
                                     deliveredTimeNanos: HostClock.nowNanos(), pointSize: CGSize(width: 320, height: 180), scale: 2))
        for _ in 0..<200 where outputs.count == before { try await Task.sleep(for: .milliseconds(5)) }
        return try #require(outputs.last)
    }

    @Test func spacesKeyframesViewersAskFor() async throws {
        let buffer = try Self.frame()
        let outputs = Outputs()
        let encoder = HEVCEncoder(configuration: .init(averageBitRate: 6_000_000)) { outputs.append($0.frame.isKeyframe) }
        #expect(try await Self.encodeOne(encoder, outputs, buffer))
        // The stream's first keyframe doesn't hold back a viewer that just opened it.
        #expect(encoder.requestRecoveryKeyframe())
        #expect(try await Self.encodeOne(encoder, outputs, buffer))
        // Right after a keyframe a viewer asked for, the next request waits.
        #expect(!encoder.requestRecoveryKeyframe())
        #expect(try await !Self.encodeOne(encoder, outputs, buffer))
        // A keyframe the host needs (a new viewer, a resize) never waits.
        encoder.requestKeyframe()
        #expect(try await Self.encodeOne(encoder, outputs, buffer))
        try await Task.sleep(for: .nanoseconds(HEVCEncoder.minimumRecoverySpacing + 100_000_000))
        #expect(encoder.requestRecoveryKeyframe())
        #expect(try await Self.encodeOne(encoder, outputs, buffer))
    }
}

private final class Outputs: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func append(_ value: Bool) { lock.lock(); values.append(value); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    var last: Bool? { lock.lock(); defer { lock.unlock() }; return values.last }
}

private final class EncoderBox: @unchecked Sendable {
    var encoder: HEVCEncoder?
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Child windows (menus, popovers) are sent as HEVC with an alpha layer so
/// their rounded, translucent edges composite over the viewer's desktop.
@Suite(.serialized) struct HEVCAlphaRoundTripTests {
    private static let width = 320
    private static let height = 192

    /// Left half fully transparent, right half opaque red (premultiplied BGRA).
    private static func makeHalfTransparentFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        #expect(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess)
        let frame = try #require(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = base + y * stride + x * 4
                let opaque = x >= width / 2
                pixel[0] = 0; pixel[1] = 0
                pixel[2] = opaque ? 255 : 0
                pixel[3] = opaque ? 255 : 0
            }
        }
        return frame
    }

    @Test func preservesAlpha() async throws {
        let source = try Self.makeHalfTransparentFrame()
        let decoded = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DecodedFrame, Error>) in
            let once = Once()
            let decoder = HEVCDecoder { frame in
                if once.claim() { continuation.resume(returning: frame) }
            }
            let encoder = HEVCEncoder(configuration: .init(averageBitRate: 12_000_000, alpha: true)) { output in
                #expect(output.frame.hasAlpha)
                guard let bytes = try? output.frame.serialized(),
                      let parsed = try? EncodedVideoFrame(serialized: bytes) else { return }
                decoder.decode(parsed, receivedTimeNanos: HostClock.nowNanos())
            }
            let now = HostClock.nowNanos()
            for index in 0..<3 {
                encoder.encode(CapturedFrame(
                    pixelBuffer: source, captureTimeNanos: now + UInt64(index) * 16_000_000,
                    deliveredTimeNanos: now, pointSize: CGSize(width: Self.width / 2, height: Self.height / 2), scale: 2))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if once.claim() { continuation.resume(throwing: CancellationError()) }
                withExtendedLifetime((encoder, decoder)) {}
            }
        }
        #expect(decoded.hasAlpha)
        #expect(CVPixelBufferGetPixelFormatType(decoded.pixelBuffer) == kCVPixelFormatType_32BGRA)
        let buffer = decoded.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        func pixel(_ x: Int, _ y: Int) -> (b: Int, g: Int, r: Int, a: Int) {
            let p = base + y * stride + x * 4
            return (Int(p[0]), Int(p[1]), Int(p[2]), Int(p[3]))
        }
        let clear = pixel(Self.width / 4, Self.height / 2)
        let red = pixel(Self.width * 3 / 4, Self.height / 2)
        #expect(clear.a <= 8, "transparent half came back with alpha \(clear.a)")
        #expect(red.a >= 247, "opaque half came back with alpha \(red.a)")
        #expect(red.r >= 230 && red.g <= 30 && red.b <= 30, "opaque half color \(red)")
    }
}

/// A desktop's strips: every host frame's strips all arrive, so the viewer
/// never shows strips of two host frames together (a tear between tiles).
@Suite(.serialized) struct TiledEncoderTests {
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var strips: [UInt64: (mask: UInt8, arrived: UInt8)] = [:]
        func add(_ frame: EncodedVideoFrame) {
            guard let tile = frame.tile else { return }
            lock.lock()
            var entry = strips[frame.captureTimeNanos] ?? (tile.mask, 0)
            entry.arrived |= UInt8(1) << tile.index
            strips[frame.captureTimeNanos] = entry
            lock.unlock()
        }
        var snapshot: [UInt64: (mask: UInt8, arrived: UInt8)] { lock.lock(); defer { lock.unlock() }; return strips }
    }

    @Test(arguments: [30, 45])
    func desktopCapsWholePicturesAndDrainsTheLatestChangeAtIdle(_ rate: Int) async throws {
        let received = Received()
        let encoder = try #require(TiledEncoder(streamIDs: [1, 2, 3, 4], configuration: .init()) { _, output in
            received.add(output.frame)
        })
        defer { encoder.invalidate() }
        let pixels = try Self.frame(width: 640, height: 368)
        encoder.setCaptureFrameRate(rate)
        let clock = ContinuousClock()
        let start = clock.now
        for index in 0..<90 {
            try await clock.sleep(until: start + .microseconds(index * 1_000_000 / 90))
            encoder.encode(CapturedFrame(pixelBuffer: pixels, captureTimeNanos: UInt64(index + 1),
                                         deliveredTimeNanos: HostClock.nowNanos(),
                                         pointSize: CGSize(width: 640, height: 368), scale: 1))
        }
        for _ in 0..<100 where received.snapshot[90]?.arrived != 0b1111 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let frames = received.snapshot
        #expect(frames[90]?.arrived == 0b1111)
        #expect(frames.count > 1)
        #expect(frames.count <= rate + 2)
        #expect(frames.values.allSatisfy { $0.mask == 0b1111 && $0.arrived == $0.mask })
    }

    private static func frame(width: Int = 1920, height: Int = 1080) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(nil, width, height, WindowCaptureSession.pixelFormat, attributes, &buffer) == kCVReturnSuccess)
        let frame = try #require(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(frame, plane)!
            // Noise: every strip takes real encoding time.
            arc4random_buf(base, CVPixelBufferGetBytesPerRowOfPlane(frame, plane) * CVPixelBufferGetHeightOfPlane(frame, plane))
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }

    /// Captures arriving faster than the strips encode: the encoders are busy
    /// at different moments, and each used to drop its own strip of a frame.
    @Test func everyFrameSendsAllItsStrips() async throws {
        let received = Received()
        let encoder = try #require(TiledEncoder(streamIDs: [1, 2, 3, 4],
                                                configuration: .init(averageBitRate: 40_000_000)) { _, output in
            received.add(output.frame)
        })
        defer { encoder.invalidate() }
        let buffers = try (0..<4).map { _ in try Self.frame() }
        var last: UInt64 = 0
        for index in 0..<60 {
            last = HostClock.nowNanos()
            encoder.encode(CapturedFrame(pixelBuffer: buffers[index % buffers.count], captureTimeNanos: last,
                                         deliveredTimeNanos: last, pointSize: CGSize(width: 960, height: 540), scale: 2))
            try await Task.sleep(for: .milliseconds(2))
        }
        for _ in 0..<400 where received.snapshot[last]?.arrived != 0b1111 { try await Task.sleep(for: .milliseconds(5)) }
        let frames = received.snapshot
        #expect(frames[last]?.arrived == 0b1111, "the newest capture is sent in full")
        let partial = frames.values.filter { $0.arrived != $0.mask }.count
        #expect(partial == 0, "\(partial) of \(frames.count) host frames missed strips their mask named")
    }

    @Test func mainProfileStripsKeepSubsampledChromaAtTheirOrigins() async throws {
        let width = 640, height = 368
        let layout = TileLayout.strips(pixelHeight: height, count: 4)
        let colors: [UInt8] = [48, 96, 160, 208]
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:],
                          kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                    attributes, &buffer) == kCVReturnSuccess)
        let source = try #require(buffer)
        CVPixelBufferLockBaseAddress(source, [])
        let luma = CVPixelBufferGetBaseAddressOfPlane(source, 0)!
        memset(luma, 128, CVPixelBufferGetBytesPerRowOfPlane(source, 0) * height)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(source, 1)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        for (index, strip) in layout.enumerated() {
            for y in (strip.y / 2)..<((strip.y + strip.height) / 2) {
                for x in 0..<(width / 2) {
                    chroma[y * stride + x * 2] = x < width / 4 ? colors[index] : 128
                    chroma[y * stride + x * 2 + 1] = 128
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])

        let (frames, output) = AsyncStream<DecodedFrame>.makeStream()
        let decoders = (0..<4).map { _ in HEVCDecoder { output.yield($0) } }
        let encoder = try #require(TiledEncoder(streamIDs: [1, 2, 3, 4],
                                                configuration: .init(chroma: .yuv420)) { id, encoded in
            let sps = encoded.frame.parameterSets.first { ($0.first ?? 0) >> 1 == 33 }
            // The SPS's profile_tier_level follows its first byte after the NAL header.
            #expect(sps.flatMap { $0.dropFirst(3).first }.map { $0 & 0x1f } == 1)
            decoders[Int(id) - 1].decode(encoded.frame, receivedTimeNanos: HostClock.nowNanos())
        })
        defer { encoder.invalidate() }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            output.finish()
        }
        defer { timeout.cancel() }
        let now = HostClock.nowNanos()
        encoder.encode(CapturedFrame(pixelBuffer: source, captureTimeNanos: now, deliveredTimeNanos: now,
                                     pointSize: CGSize(width: width, height: height), scale: 1))
        var decoded: Set<Int> = []
        for await frame in frames {
            let tile = try #require(frame.tile)
            let index = Int(tile.index)
            try #require(layout.indices.contains(index))
            let strip = layout[index]
            #expect(Int(tile.originY) == strip.y)
            #expect(Int(tile.canvasHeight) == height)
            #expect(tile.mask == 0b1111)
            #expect(frame.pixelWidth == width)
            #expect(frame.pixelHeight == strip.height)
            let pixels = frame.pixelBuffer
            try #require(CVPixelBufferGetPixelFormatType(pixels) == HEVCDecoder.outputPixelFormat)
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let cb = CVPixelBufferGetBaseAddressOfPlane(pixels, 1)!.assumingMemoryBound(to: UInt8.self)
            let row = cb + (strip.height / 2) * CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
            #expect(abs(Int(row[width / 2]) - Int(colors[index])) < 8)
            #expect(abs(Int(row[width * 3 / 2]) - 128) < 8)
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            decoded.insert(index)
            if decoded.count == 4 { break }
        }
        #expect(decoded == [0, 1, 2, 3])
    }

    @Test func aReplacedFrameKeepsItsChanges() {
        func captured(_ rects: [CGRect]?) -> CapturedFrame {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 16, 16, WindowCaptureSession.pixelFormat, nil, &buffer)
            return CapturedFrame(pixelBuffer: buffer!, captureTimeNanos: 1, deliveredTimeNanos: 1,
                                 pointSize: CGSize(width: 16, height: 16), scale: 1, dirtyRects: rects)
        }
        let top = CGRect(x: 0, y: 0, width: 10, height: 2), bottom = CGRect(x: 0, y: 12, width: 10, height: 2)
        #expect(TiledEncoder.merging(captured([bottom]), into: captured([top])).dirtyRects == [top, bottom])
        #expect(TiledEncoder.merging(captured([bottom]), into: nil).dirtyRects == [bottom])
        #expect(TiledEncoder.merging(captured([bottom]), into: captured(nil)).dirtyRects == nil)
    }
}
