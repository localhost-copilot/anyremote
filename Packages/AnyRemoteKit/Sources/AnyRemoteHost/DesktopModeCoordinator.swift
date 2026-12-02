import CoreGraphics

/// Queue-confined. Each format opens its own capture, and all captures must
/// be ready before the first viewer can change their shared display mode.
struct DesktopModeCoordinator {
    struct Mode: Equatable {
        let streamID: UInt16
        let size: CGSize?
        let frameRate: Int
    }

    enum Completion {
        case ready
        case closeFormat
        case inactive
    }

    private enum CaptureState { case starting, ready, failed }

    private struct Viewer {
        let sessionID: UInt32
        let streamID: UInt16
        var size: CGSize?
        var frameRate: Int
    }

    private var viewers: [Viewer] = []
    private var captures: [UInt16: CaptureState] = [:]

    var isEmpty: Bool { viewers.isEmpty }

    var desiredMode: Mode? {
        guard let leader = viewers.first, captures.values.allSatisfy({ $0 == .ready }) else { return nil }
        return Mode(streamID: leader.streamID, size: leader.size, frameRate: leader.frameRate)
    }

    /// A capture that is still starting leaves the current display mode in place.
    var shouldRestoreOriginal: Bool {
        isEmpty || desiredMode.map { $0.size == nil } == true
    }

    mutating func addViewer(_ sessionID: UInt32, streamID: UInt16, frameRate: Int) {
        viewers.append(Viewer(sessionID: sessionID, streamID: streamID, frameRate: frameRate))
        if captures[streamID] == nil { captures[streamID] = .starting }
    }

    /// Returns the stream ID when this was the capture's last viewer.
    mutating func removeViewer(_ sessionID: UInt32) -> UInt16? {
        guard let index = viewers.firstIndex(where: { $0.sessionID == sessionID }) else { return nil }
        let streamID = viewers.remove(at: index).streamID
        guard !viewers.contains(where: { $0.streamID == streamID }) else { return nil }
        captures[streamID] = nil
        return streamID
    }

    mutating func requestSize(_ size: CGSize?, from sessionID: UInt32) {
        guard let index = viewers.firstIndex(where: { $0.sessionID == sessionID }) else { return }
        viewers[index].size = size
    }

    mutating func requestFrameRate(_ rate: Int, from sessionID: UInt32) {
        guard let index = viewers.firstIndex(where: { $0.sessionID == sessionID }) else { return }
        viewers[index].frameRate = rate
    }

    mutating func beginSwitch() {
        captures = captures.mapValues { _ in .starting }
    }

    func captureIsStarting(_ streamID: UInt16) -> Bool { captures[streamID] == .starting }

    mutating func completeCapture(_ streamID: UInt16, succeeded: Bool) -> Completion {
        guard captures[streamID] == .starting else { return .inactive }
        captures[streamID] = succeeded ? .ready : .failed
        return succeeded ? .ready : .closeFormat
    }
}
