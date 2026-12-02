import AnyRemoteWindowControl
import CoreGraphics
import Foundation
import OSLog

private let log = Logger(subsystem: "com.localhost-copilot.anyremote", category: "DesktopLayout")

/// Tracks which windows still have the frames left by the latest display
/// change. A change between display configurations drops that window from
/// the restore, even if later configurations move it again.
struct DesktopWindowLayout: Sendable {
    struct Window: Hashable, Sendable {
        let id: CGWindowID
        let pid: pid_t

        init(id: CGWindowID, pid: pid_t) {
            self.id = id
            self.pid = pid
        }

        init(_ window: WindowServerWindow) { self.init(id: window.id, pid: window.pid) }
    }

    struct Frame: Sendable {
        let onScreen: CGRect
        let accessibility: CGRect
    }

    struct Restore: Equatable, Sendable {
        let window: Window
        let expectedFrame: CGRect
        let originalFrame: CGRect
    }

    let displayFrame: CGRect
    private let originals: [Window: Frame]
    private var expected: [Window: CGRect]

    init(displayFrame: CGRect, frames: [Window: Frame]) {
        self.displayFrame = displayFrame
        originals = frames
        expected = frames.mapValues(\.onScreen)
    }

    mutating func beforeModeChange(_ current: [Window: CGRect]) {
        expected = expected.filter { current[$0.key] == $0.value }
    }

    mutating func afterModeChange(_ current: [Window: CGRect]) {
        expected = expected.keys.reduce(into: [:]) { $0[$1] = current[$1] }
    }

    func restorations(afterRelease current: [Window: CGRect], displayFrame restored: CGRect) -> [Restore] {
        guard restored.size == displayFrame.size else { return [] }
        let dx = restored.minX - displayFrame.minX
        let dy = restored.minY - displayFrame.minY
        return expected.keys.compactMap { window in
            guard let original = originals[window], let current = current[window],
                  current != original.onScreen.offsetBy(dx: dx, dy: dy) else { return nil }
            return Restore(window: window, expectedFrame: current,
                           originalFrame: original.accessibility.offsetBy(dx: dx, dy: dy))
        }
    }

    static func onScreenFrames() -> [Window: CGRect] {
        Dictionary(WindowServerWindow.onScreen().map { (Window($0), $0.frame) },
                   uniquingKeysWith: { first, _ in first })
    }

    static func capture(on displayFrame: CGRect) -> DesktopWindowLayout {
        guard AccessibilityPermission.isGranted else { return DesktopWindowLayout(displayFrame: displayFrame, frames: [:]) }
        let candidates = WindowServerWindow.onScreen().filter { window in
            window.layer == 0 && window.alpha > 0.01 &&
                displayFrame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY))
        }
        var frames: [Window: Frame] = [:]
        for (pid, windows) in Dictionary(grouping: candidates, by: \.pid) {
            let standard = AXWindow.standardWindowIDs(pid: pid)
            for window in windows where standard.contains(window.id) {
                guard let ax = try? AXWindow(pid: pid, windowID: window.id), !ax.isFullScreen,
                      let position = ax.position, let size = ax.size,
                      let current = WindowServerWindow.describe(window.id),
                      current.pid == pid, current.isOnScreen, current.frame == window.frame else { continue }
                frames[Window(window)] = Frame(onScreen: current.frame, accessibility: CGRect(origin: position, size: size))
            }
        }
        return DesktopWindowLayout(displayFrame: displayFrame, frames: frames)
    }

    static func restore(_ changes: [Restore]) {
        for change in changes {
            let window = change.window
            guard let ax = try? AXWindow(pid: window.pid, windowID: window.id), !ax.isFullScreen, !ax.isMinimized,
                  let position = ax.position, let size = ax.size,
                  let current = WindowServerWindow.describe(window.id), current.pid == window.pid, current.isOnScreen,
                  current.frame == change.expectedFrame else { continue }
            let original = change.originalFrame
            // A reduced window can move back into its old place before it grows.
            if position != original.origin { try? ax.setPosition(original.origin) }
            if size != original.size { try? ax.setSize(original.size) }
            if ax.position != original.origin { try? ax.setPosition(original.origin) }
            log.debug("restoring layout for window \(window.id)")
        }
    }
}
