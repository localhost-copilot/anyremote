import Foundation

/// Datagram framing for video frames.
///
/// Layout (big-endian, 12 bytes):
/// ```
/// u8  version        (1)
/// u8  kind           (1 = video fragment)
/// u16 streamID
/// u32 frameSequence
/// u16 fragmentIndex
/// u16 fragmentCount
/// ... payload
/// ```
public struct VideoFragmentHeader: Equatable, Sendable {
    public static let size = 12
    static let version: UInt8 = 1
    static let kindVideo: UInt8 = 1

    public var streamID: UInt16
    public var frameSequence: UInt32
    public var fragmentIndex: UInt16
    public var fragmentCount: UInt16

    public init(streamID: UInt16, frameSequence: UInt32, fragmentIndex: UInt16, fragmentCount: UInt16) {
        self.streamID = streamID
        self.frameSequence = frameSequence
        self.fragmentIndex = fragmentIndex
        self.fragmentCount = fragmentCount
    }
}

public enum VideoFragmenter {
    /// Splits one serialized frame into datagrams no larger than `maximumDatagramSize`.
    public static func fragment(
        _ frame: Data,
        streamID: UInt16,
        frameSequence: UInt32,
        maximumDatagramSize: Int = 1200
    ) throws -> [Data] {
        let payloadSize = maximumDatagramSize - VideoFragmentHeader.size
        guard payloadSize > 0, !frame.isEmpty else { throw WireError.invalidField("fragment size") }
        let count = (frame.count + payloadSize - 1) / payloadSize
        guard count <= Int(UInt16.max) else { throw WireError.oversized }

        var datagrams: [Data] = []
        datagrams.reserveCapacity(count)
        var start = frame.startIndex
        for index in 0..<count {
            let end = min(start + payloadSize, frame.endIndex)
            var writer = ByteWriter(capacity: VideoFragmentHeader.size + (end - start))
            writer.u8(VideoFragmentHeader.version)
            writer.u8(VideoFragmentHeader.kindVideo)
            writer.u16(streamID)
            writer.u32(frameSequence)
            writer.u16(UInt16(index))
            writer.u16(UInt16(count))
            writer.bytes(frame[start..<end])
            datagrams.append(writer.data)
            start = end
        }
        return datagrams
    }

    public static func parse(_ datagram: Data) throws -> (VideoFragmentHeader, Data) {
        var reader = ByteReader(datagram)
        let header = try readHeader(&reader)
        return (header, reader.rest())
    }

    static func readHeader(_ reader: inout ByteReader) throws -> VideoFragmentHeader {
        let version = try reader.u8()
        guard version == VideoFragmentHeader.version else { throw WireError.unsupportedVersion(version) }
        let kind = try reader.u8()
        guard kind == VideoFragmentHeader.kindVideo else { throw WireError.unknownKind(kind) }
        let header = VideoFragmentHeader(
            streamID: try reader.u16(),
            frameSequence: try reader.u32(),
            fragmentIndex: try reader.u16(),
            fragmentCount: try reader.u16()
        )
        guard header.fragmentCount > 0, header.fragmentIndex < header.fragmentCount else {
            throw WireError.invalidField("fragment index")
        }
        return header
    }
}

/// Reassembles fragments of one stream into complete frames.
///
/// Policy is latest-wins: once a frame completes, any older incomplete frame
/// is abandoned and reported as dropped so the receiver can request a
/// keyframe. An eviction also advances the loss watermark so late fragments
/// cannot revive a frame the receiver has already counted as lost.
public struct VideoReassembler: Sendable {
    public struct Output: Equatable, Sendable {
        public var frames: [(sequence: UInt32, data: Data)]
        /// Frames known to be lost or abandoned by this call.
        public var droppedFrameCount: UInt32

        static let empty = Output(frames: [], droppedFrameCount: 0)

        public static func == (lhs: Output, rhs: Output) -> Bool {
            lhs.droppedFrameCount == rhs.droppedFrameCount
                && lhs.frames.map(\.sequence) == rhs.frames.map(\.sequence)
                && lhs.frames.map(\.data) == rhs.frames.map(\.data)
        }
    }

    private struct Partial {
        private(set) var datagrams: [Data?]
        private(set) var received = 0
        private(set) var retainedBytes = 0

        init(fragmentCount: Int) {
            datagrams = Array(repeating: nil, count: fragmentCount)
        }

        mutating func append(_ datagram: Data, at index: Int) -> Bool {
            datagrams[index] = datagram
            received += 1
            retainedBytes += datagram.count
            return received == datagrams.count
        }

        func assemble() -> Data {
            var frame = Data()
            let headerSize = VideoFragmentHeader.size
            frame.reserveCapacity(retainedBytes - received * headerSize)
            for datagram in datagrams {
                frame.append(datagram!.dropFirst(headerSize))
            }
            return frame
        }
    }

    public let streamID: UInt16
    public let maximumPendingFrames: Int
    /// Budget for retained datagrams, including their headers.
    public let maximumPendingBytes: Int
    /// Bounds fragment tables independently of their payload.
    public let maximumFragmentsPerFrame: Int
    private var partials: [UInt32: Partial] = [:]
    private var retainedBytes = 0
    /// Every sequence through this point was delivered or accounted for as lost.
    private var lastResolved: UInt32?

    public init(streamID: UInt16, maximumPendingFrames: Int = 8,
                maximumPendingBytes: Int = 16 * 1024 * 1024, maximumFragmentsPerFrame: Int = 16_384) {
        precondition(maximumPendingFrames > 0)
        precondition(maximumPendingBytes > VideoFragmentHeader.size)
        precondition((1...Int(UInt16.max)).contains(maximumFragmentsPerFrame))
        self.streamID = streamID
        self.maximumPendingFrames = maximumPendingFrames
        self.maximumPendingBytes = maximumPendingBytes
        self.maximumFragmentsPerFrame = maximumFragmentsPerFrame
    }

    public var pendingFrameCount: Int { partials.count }

    public enum FragmentProgress: Equatable, Sendable {
        case ignored, accepted, repeatedPendingTail(fragmentCount: Int)
    }

    /// How the most recent datagram affected reassembly, including while
    /// there are no completed or dropped frames to report.
    public private(set) var fragmentProgress: FragmentProgress = .ignored

    public mutating func accept(_ datagram: Data) throws -> Output {
        fragmentProgress = .ignored
        var reader = ByteReader(datagram)
        let header = try VideoFragmenter.readHeader(&reader)
        let sequenceNumber = header.frameSequence
        guard header.streamID == streamID, admits(sequenceNumber) else { return .empty }
        let fragmentCount = Int(header.fragmentCount)
        let index = Int(header.fragmentIndex)

        if let partial = partials[sequenceNumber] {
            guard partial.datagrams.count == fragmentCount else {
                throw WireError.invalidField("inconsistent fragment count")
            }
            if partial.datagrams[index] != nil {
                if index == fragmentCount - 1 { fragmentProgress = .repeatedPendingTail(fragmentCount: fragmentCount) }
                return .empty
            }
        }
        guard fragmentCount <= maximumFragmentsPerFrame, datagram.count <= maximumPendingBytes else {
            throw WireError.oversized
        }

        var dropped: UInt32 = 0
        let needsPendingSlot = fragmentCount > 1 && partials[sequenceNumber] == nil
        let remainingBudget = maximumPendingBytes - datagram.count
        while (needsPendingSlot && partials.count >= maximumPendingFrames) || retainedBytes > remainingBudget {
            let oldest = oldestPending()!
            let abandon = sequence(sequenceNumber, isBefore: oldest) ? sequenceNumber : oldest
            dropped += resolve(through: abandon, delivered: false)
            if abandon == sequenceNumber {
                return Output(frames: [], droppedFrameCount: dropped)
            }
        }

        let complete = partials[sequenceNumber, default: Partial(fragmentCount: fragmentCount)].append(datagram, at: index)
        retainedBytes += datagram.count
        fragmentProgress = .accepted
        guard complete else {
            return dropped == 0 ? .empty : Output(frames: [], droppedFrameCount: dropped)
        }

        let completed = partials[sequenceNumber]!
        dropped += resolve(through: sequenceNumber, delivered: true)
        return Output(frames: [(sequenceNumber, completed.assemble())], droppedFrameCount: dropped)
    }

    private func admits(_ candidate: UInt32) -> Bool {
        if let lastResolved { return sequence(lastResolved, isBefore: candidate) }
        if partials[candidate] != nil { return true }
        guard let oldest = oldestPending() else { return true }
        // Before the first resolution, all pending frames must fit inside a
        // half-range. Otherwise even the oldest pending frame is ambiguous.
        return sequence(oldest, isBefore: candidate)
            || (sequence(candidate, isBefore: oldest) && partials.keys.allSatisfy { sequence(candidate, isBefore: $0) })
    }

    private func oldestPending() -> UInt32? {
        partials.keys.min(by: { sequence($0, isBefore: $1) })
    }

    private mutating func resolve(through sequenceNumber: UInt32, delivered: Bool) -> UInt32 {
        let previous = lastResolved
        lastResolved = sequenceNumber
        var earlierPartials: UInt32 = 0
        for id in partials.keys where id == sequenceNumber || sequence(id, isBefore: sequenceNumber) {
            if id != sequenceNumber { earlierPartials += 1 }
            retainedBytes -= partials.removeValue(forKey: id)!.retainedBytes
        }
        // Count the gap here, including losses skipped by eviction. Before
        // the first resolution we can count known partials only.
        let resolved = previous.map { sequenceNumber &- $0 } ?? (earlierPartials + 1)
        return delivered ? resolved - 1 : resolved
    }
}

/// Decides which decoded-order frames may be submitted to the decoder after
/// loss. After any drop, only a keyframe can restart decoding.
public struct KeyframeGate: Sendable {
    public private(set) var awaitingKeyframe = true

    public init() {}

    /// Returns true when the receiver should ask the sender for a keyframe.
    public mutating func noteDropped() -> Bool {
        let shouldRequest = !awaitingKeyframe
        awaitingKeyframe = true
        return shouldRequest
    }

    public mutating func admit(isKeyframe: Bool) -> Bool {
        if isKeyframe { awaitingKeyframe = false }
        return !awaitingKeyframe
    }
}
