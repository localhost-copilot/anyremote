import CoreGraphics
import Testing
@testable import AnyRemoteHost

@Suite struct DesktopModeCoordinatorTests {
    private let rext: UInt16 = 2
    private let main: UInt16 = 6

    private func withMacViewer() -> DesktopModeCoordinator {
        var desktop = DesktopModeCoordinator()
        desktop.addViewer(1, streamID: rext, frameRate: 120)
        _ = desktop.completeCapture(rext, succeeded: true)
        return desktop
    }

    @Test func failedSwitchClosesOnlyTheFailedFormat() {
        var desktop = withMacViewer()
        desktop.addViewer(2, streamID: main, frameRate: 60)
        desktop.addViewer(3, streamID: main, frameRate: 60)
        _ = desktop.completeCapture(main, succeeded: true)
        let requested = CGSize(width: 1280, height: 720)
        desktop.requestSize(requested, from: 1)
        desktop.beginSwitch()

        #expect(desktop.completeCapture(main, succeeded: false) == .closeFormat)
        #expect(desktop.completeCapture(rext, succeeded: true) == .ready)
        #expect(desktop.desiredMode == nil)
        #expect(desktop.removeViewer(2) == nil)
        #expect(desktop.desiredMode == nil)
        #expect(desktop.removeViewer(3) == main)
        #expect(desktop.desiredMode == .init(streamID: rext, size: requested, frameRate: 120))
    }

    @Test(arguments: [true, false])
    func pendingLeaderResizeSurvivesStartupFailureOrDeparture(startFails: Bool) {
        var desktop = withMacViewer()
        desktop.addViewer(2, streamID: main, frameRate: 60)
        let size = CGSize(width: 1000, height: 700)
        desktop.requestSize(size, from: 1)
        #expect(desktop.desiredMode == nil)
        if startFails {
            #expect(desktop.completeCapture(main, succeeded: false) == .closeFormat)
        }
        #expect(desktop.removeViewer(2) == main)
        #expect(desktop.desiredMode?.size == size)
        if !startFails {
            #expect(desktop.completeCapture(main, succeeded: true) == .inactive)
            #expect(desktop.desiredMode?.size == size)
        }
    }

    @Test func followerRateTakesEffectOnlyAfterItBecomesTheDesktopLeader() {
        var desktop = withMacViewer()
        desktop.addViewer(2, streamID: main, frameRate: 60)
        _ = desktop.completeCapture(main, succeeded: true)
        let macSize = CGSize(width: 1600, height: 1000)
        let mainSize = CGSize(width: 720, height: 1280)
        desktop.requestSize(macSize, from: 1)
        desktop.requestSize(mainSize, from: 2)
        desktop.requestFrameRate(90, from: 2)
        #expect(desktop.desiredMode == .init(streamID: rext, size: macSize, frameRate: 120))

        #expect(desktop.removeViewer(1) == rext)
        #expect(desktop.desiredMode == .init(streamID: main, size: mainSize, frameRate: 90))
    }
}
