@testable import AnyRemoteHost
import AnyRemoteWire
import CoreGraphics
import Foundation
import Testing

struct AppActorTests {
    private func desktopClickActor(sessionID: UInt32) throws -> AppActor {
        let source = try #require(CGEventSource(stateID: .privateState))
        source.userData = LocalInputMonitor.desktopTag(sessionID: sessionID)
        let click = try #require(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        return try #require(LocalInputMonitor.actor(
            sourcePID: Int64(getpid()), tag: click.getIntegerValueField(.eventSourceUserData)
        ))
    }

    @Test func closingAWindowThenClickingTheAppInFullDesktopKeepsItsWindowsThere() throws {
        let sessionID: UInt32 = 8
        let app: pid_t = 900_003
        let actors = AppActors()
        var streams: [StreamDescription.Role] = [.window]
        func destination() -> WindowArrivalPolicy.Destination {
            let routing = WindowArrivalPolicy(sessionID: sessionID, hasWindowStream: streams.contains(.window),
                                              hasDisplayStream: streams.contains(.display))
            return routing.destination(pid: app, actor: actors.actor(of: app), launchPID: nil, successorPID: nil)
        }

        actors.note(.viewer(sessionID), pid: app)
        #expect(destination() == .openForViewer)
        streams.removeAll()
        streams.append(.display)
        #expect(destination() == .sendHomeIfVirtual)

        actors.note(try desktopClickActor(sessionID: sessionID), pid: app)
        #expect(actors.actor(of: app) == .desktopViewer(sessionID))
        #expect(destination() == .ignore)

        actors.note(.host, pid: app)
        #expect(destination() == .sendHomeIfVirtual)
    }

    @Test func desktopInputKeepsWindowsOnTheDesktopEvenWithAMirrorOpen() throws {
        let sessionID: UInt32 = 8
        let app: pid_t = 900_003
        let actors = AppActors()
        let mixed = WindowArrivalPolicy(sessionID: sessionID, hasWindowStream: true, hasDisplayStream: true)
        let otherViewer = WindowArrivalPolicy(sessionID: 7, hasWindowStream: true, hasDisplayStream: false)

        actors.note(try desktopClickActor(sessionID: sessionID), pid: app)
        #expect(mixed.destination(pid: app, actor: actors.actor(of: app),
                                  launchPID: nil, successorPID: app) == .ignore)
        #expect(otherViewer.destination(pid: app, actor: actors.actor(of: app),
                                        launchPID: nil, successorPID: nil) == .ignore)

        actors.note(.viewer(sessionID), pid: app)
        #expect(mixed.destination(pid: app, actor: actors.actor(of: app),
                                  launchPID: nil, successorPID: nil) == .openForViewer)
    }

    @Test func explicitLaunchAndWindowModeCanOpenWindows() {
        let launchPID: pid_t = 900_004
        let desktop = WindowArrivalPolicy(sessionID: 8, hasWindowStream: false, hasDisplayStream: true)
        let window = WindowArrivalPolicy(sessionID: 7, hasWindowStream: true, hasDisplayStream: false)
        #expect(desktop.destination(pid: launchPID, actor: nil,
                                    launchPID: launchPID, successorPID: nil) == .openForViewer)
        #expect(desktop.destination(pid: launchPID, actor: .viewer(8),
                                    launchPID: nil, successorPID: nil) == .sendHomeIfVirtual)
        #expect(window.destination(pid: launchPID, actor: .viewer(7),
                                   launchPID: nil, successorPID: nil) == .openForViewer)
    }

    @Test func appsActForWhoeverActedOnThemLast() {
        let actors = AppActors()
        // Not a running process: no launcher to go by either.
        let editor: pid_t = 900_002
        #expect(actors.actor(of: editor) == nil)

        actors.note(.viewer(7), pid: editor)
        #expect(actors.actor(of: editor) == .viewer(7))
        // This Mac's user types in it: what it opens next is theirs, until the viewer acts again.
        actors.note(.host, pid: editor)
        #expect(actors.actor(of: editor) == .host)
        actors.note(.viewer(7), pid: editor)
        #expect(actors.actor(of: editor) == .viewer(7))

        // This host itself acts for no one.
        actors.note(.host, pid: getpid())
        #expect(actors.actor(of: getpid()) == nil)
    }
}
