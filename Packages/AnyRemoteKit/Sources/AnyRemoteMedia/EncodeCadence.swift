import AnyRemoteWire
import Dispatch

/// An encoder's queue-confined admission clock. Below 60 fps, ScreenCaptureKit
/// can deliver faster than the viewer can decode. The encoder keeps one latest
/// picture until the next slot so a final change is sent even if capture goes idle.
struct EncodeCadence {
    var frameRate: Int
    private var lastAdmission: DispatchTime?
    private var wakeDeadline: DispatchTime?

    init(frameRate: Int) {
        self.frameRate = frameRate
    }

    mutating func wait(on queue: DispatchQueue, retry: @escaping @Sendable () -> Void) -> Bool {
        let now = DispatchTime.now()
        if let deadline = earliestAdmission, deadline > now {
            if wakeDeadline != deadline {
                wakeDeadline = deadline
                queue.asyncAfter(deadline: deadline, execute: retry)
            }
            return true
        }
        wakeDeadline = nil
        lastAdmission = frameRate < FrameRate.standard ? now : nil
        return false
    }

    private var earliestAdmission: DispatchTime? {
        guard frameRate > 0, frameRate < FrameRate.standard, let lastAdmission else { return nil }
        let interval = (1_000_000_000 + frameRate - 1) / frameRate
        return lastAdmission + .nanoseconds(interval)
    }
}
