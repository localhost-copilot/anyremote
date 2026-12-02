import Foundation
import Testing
@testable import AnyRemoteWire

/// Optional additions on the sealed control channel preserve compatibility.
@Suite struct AuthenticateMessageTests {
    private let screen = ViewerScreen(id: 2, size: CGSize(width: 1920, height: 1080))

    @Test func screensRoundTrip() throws {
        let messages: [ControlMessage] = [
            .authenticate(viewerName: "MacBook Pro", takeOver: false, screen: screen),
            .focus(streamID: 7, screen: screen),
            .focus(streamID: 7),
        ]
        for message in messages {
            #expect(try ControlCoding.decode(ControlMessage.self, from: ControlCoding.encode(message)) == message)
        }
    }

    @Test func videoCapRoundTrips() throws {
        for message: ControlMessage in [.maximumBitRate(30_000_000), .maximumBitRate(nil)] {
            #expect(try ControlCoding.decode(ControlMessage.self, from: ControlCoding.encode(message)) == message)
        }
    }

    @Test func frameRateRoundTrips() throws {
        let message = ControlMessage.frameRate(144)
        #expect(try ControlCoding.decode(ControlMessage.self, from: ControlCoding.encode(message)) == message)
    }

    @Test func frameRatesStayWithinWhatHostsSupport() {
        #expect(FrameRate.clamped(Int.min) == 30)
        #expect(FrameRate.clamped(30) == 30)
        #expect(FrameRate.clamped(38) == 45)
        #expect(FrameRate.clamped(45) == 45)
        #expect(FrameRate.clamped(75) == 60)
        #expect(FrameRate.clamped(120) == 120)
        #expect(FrameRate.clamped(Int.max) == 144)
        #expect(FrameRate.supported.contains(FrameRate.standard))
    }

    @Test func olderViewersDecodeWithoutScreens() throws {
        // What viewers before the screens send.
        let authenticate = Data(#"{"authenticate":{"viewerName":"mini","takeOver":true}}"#.utf8)
        #expect(try ControlCoding.decode(ControlMessage.self, from: authenticate)
            == .authenticate(viewerName: "mini", takeOver: true, screen: nil))
        let focus = Data(#"{"focus":{"streamID":3}}"#.utf8)
        #expect(try ControlCoding.decode(ControlMessage.self, from: focus) == .focus(streamID: 3, screen: nil))
    }

    @Test func olderHostsIgnoreScreens() throws {
        // A host before the screens decodes these cases without them; the
        // extra key must not make the messages unreadable.
        struct OldAuthenticate: Decodable { let viewerName: String; let takeOver: Bool }
        struct OldFocus: Decodable { let streamID: UInt16 }
        struct OldMessage: Decodable { let authenticate: OldAuthenticate?; let focus: OldFocus? }
        let authenticate = try JSONDecoder().decode(OldMessage.self, from: ControlCoding.encode(
            ControlMessage.authenticate(viewerName: "mini", takeOver: false, screen: screen)))
        #expect(authenticate.authenticate?.viewerName == "mini")
        let focus = try JSONDecoder().decode(OldMessage.self, from: ControlCoding.encode(
            ControlMessage.focus(streamID: 9, screen: screen)))
        #expect(focus.focus?.streamID == 9)
    }

    @Test func videoCapabilitiesAreCompatibleBothWays() throws {
        // The previous synthesized enum understands the screen but has no
        // capability field. Exercise its real Codable shape in both directions.
        enum PreviousMessage: Codable, Equatable {
            case authenticate(viewerName: String, takeOver: Bool, screen: ViewerScreen?)
        }
        let previous = PreviousMessage.authenticate(viewerName: "mini", takeOver: true, screen: screen)
        let withoutCapabilities = ControlMessage.authenticate(viewerName: "mini", takeOver: true, screen: screen)
        let oldBytes = try ControlCoding.encode(previous)
        #expect(try ControlCoding.decode(ControlMessage.self, from: oldBytes) == withoutCapabilities)
        let currentWithoutCapabilities = try JSONSerialization.jsonObject(
            with: ControlCoding.encode(withoutCapabilities)) as? NSDictionary
        #expect(currentWithoutCapabilities == (try JSONSerialization.jsonObject(with: oldBytes) as? NSDictionary))

        let mainOnly = ControlMessage.authenticate(
            viewerName: "mini", takeOver: true, screen: screen,
            videoCapabilities: VideoCapabilities(supportsHEVC444: false, supportsHEVCAlpha: false))
        let newBytes = try ControlCoding.encode(mainOnly)
        #expect(try ControlCoding.decode(PreviousMessage.self, from: newBytes) == previous)
        #expect(try ControlCoding.decode(ControlMessage.self, from: newBytes) == mainOnly)
    }

    @Test func videoCapabilitiesAcknowledgementIsOptional() throws {
        let oldBytes = Data(#"{"hostID":"mac","hostName":"mini","datagramPort":47800,"displays":[],"missingPermissions":[]}"#.utf8)
        var welcome = try ControlCoding.decode(HostWelcome.self, from: oldBytes)
        #expect(welcome.videoCapabilitiesHonored == nil)
        welcome.videoCapabilitiesHonored = true
        #expect(try ControlCoding.decode(HostWelcome.self, from: ControlCoding.encode(welcome)) == welcome)
    }
}
