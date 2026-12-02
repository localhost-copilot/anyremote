import CoreGraphics
import Testing
@testable import AnyRemoteHost

@Suite struct DesktopWindowLayoutTests {
    private let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let original = CGRect(x: 1100, y: 230, width: 700, height: 650)
    private let reflowed = CGRect(x: 580, y: 110, width: 600, height: 540)
    private let window = DesktopWindowLayout.Window(id: 1, pid: 100)

    @Test func originalFramesBecomeRestorableAfterTheLastDesktopViewerLeaves() {
        var mode = DesktopModeCoordinator()
        mode.addViewer(1, streamID: 2, frameRate: 60)
        mode.addViewer(2, streamID: 6, frameRate: 60)
        #expect(!mode.shouldRestoreOriginal)
        _ = mode.completeCapture(2, succeeded: true)
        _ = mode.completeCapture(6, succeeded: true)
        let requested = CGSize(width: 1200, height: 700)
        mode.requestSize(requested, from: 1)
        mode.requestSize(requested, from: 2)
        var layout = DesktopWindowLayout(displayFrame: display, frames: [
            window: .init(onScreen: original, accessibility: original),
        ])
        layout.beforeModeChange([window: original])
        layout.afterModeChange([window: reflowed])

        _ = mode.removeViewer(1)
        #expect(!mode.shouldRestoreOriginal)
        _ = mode.removeViewer(2)
        #expect(mode.shouldRestoreOriginal)
        layout.beforeModeChange([window: reflowed])
        #expect(layout.restorations(afterRelease: [window: reflowed], displayFrame: display)
            == [.init(window: window, expectedFrame: reflowed, originalFrame: original)])
        #expect(layout.restorations(afterRelease: [window: original], displayFrame: display).isEmpty)
    }

    @Test func userMovesAndClosedWindowsStayExcludedAcrossLaterResizes() {
        let moved = DesktopWindowLayout.Window(id: 2, pid: 100)
        let closed = DesktopWindowLayout.Window(id: 3, pid: 100)
        let adjusted = reflowed.offsetBy(dx: -40, dy: -20)
        var layout = DesktopWindowLayout(displayFrame: display, frames: [
            window: .init(onScreen: original, accessibility: original),
            moved: .init(onScreen: original, accessibility: original),
            closed: .init(onScreen: original, accessibility: original),
        ])
        layout.afterModeChange([window: reflowed, moved: reflowed, closed: reflowed])
        layout.beforeModeChange([window: reflowed, moved: reflowed.offsetBy(dx: 30, dy: 30)])
        layout.afterModeChange([window: adjusted, moved: adjusted, closed: adjusted])
        layout.beforeModeChange([window: adjusted, moved: adjusted, closed: adjusted])

        #expect(layout.restorations(afterRelease: [window: adjusted, moved: adjusted, closed: adjusted],
                                    displayFrame: display)
            == [.init(window: window, expectedFrame: adjusted, originalFrame: original)])
    }
}
