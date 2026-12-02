import AnyRemoteWire
import AppKit
import Testing
@testable import AnyRemoteWindowControl

/// Shared clipboards of "different Macs" on pasteboards of their own, linked
/// directly the way a connection links them.
@MainActor
@Suite(.serialized) struct SharedClipboardTests {
    /// Both ends of one connection, and what crossed it.
    final class Link: @unchecked Sendable {
        private let lock = NSLock()
        private var _offers: [PasteboardOffer] = []
        private var _fetches = 0
        var left: SharedClipboard.Peer?
        var right: SharedClipboard.Peer?

        var offers: [PasteboardOffer] { lock.withLock { _offers } }
        var fetches: Int { lock.withLock { _fetches } }

        func carry(_ offer: PasteboardOffer, to peer: SharedClipboard.Peer?) {
            lock.withLock { _offers.append(offer) }
            peer?.receive(offer)
        }

        func fetch(from peer: SharedClipboard.Peer?, _ offerID: UInt32, _ item: Int, _ type: String,
                   _ reply: @escaping @Sendable (Data?) -> Void) {
            lock.withLock { _fetches += 1 }
            guard let peer else { return reply(nil) }
            peer.provide(offerID: offerID, item: item, type: type, reply: reply)
        }
    }

    private func pasteboard() -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        return board
    }

    /// `rightFetchHangs`: the right side's fetches never get an answer, as over a stuck connection.
    @discardableResult
    /// `rightPrefetch`: what the right side fetches of a copy before writing it.
    private func connect(_ left: SharedClipboard, _ right: SharedClipboard, leftSendsCurrent: Bool = false,
                         rightPrefetch: SharedClipboard.Prefetch = .internet,
                         rightFetchHangs: Bool = false) async -> Link {
        let link = Link()
        link.right = right.join(sendingCurrent: false, prefetch: rightPrefetch,
                                send: { [link] in link.carry($0, to: link.left) },
                                fetch: { [link] offerID, item, type, reply in
                                    if rightFetchHangs { return }
                                    link.fetch(from: link.left, offerID, item, type, reply)
                                })
        link.left = left.join(sendingCurrent: leftSendsCurrent, prefetch: .internet,
                              send: { [link] in link.carry($0, to: link.right) },
                              fetch: { [link] in link.fetch(from: link.right, $0, $1, $2, $3) })
        await offMain { left.waitUntilIdle() }
        return link
    }

    /// Waits for the clipboard's queue off the main thread. A pasteboard
    /// written here (by AppKit, as the tests do) may hand over its data
    /// only when it's read, answering on the main thread; a queue reading
    /// it while the main thread waited for that queue got nothing after a
    /// timeout, so a copy was missed now and then on a loaded machine.
    private func offMain(_ work: @escaping @Sendable () -> Void) async {
        await Task.detached(operation: work).value
    }

    private func poll(_ clipboard: SharedClipboard) async {
        await offMain { clipboard.pollNow() }
    }

    /// Waits up to `seconds` (polling every 10 ms) for `condition`, which
    /// reads pasteboards off the main thread, leaving it free to hand over
    /// data written here (see `offMain`).
    private func eventually(seconds: Double = 2, _ condition: @escaping () -> Bool) async -> Bool {
        let check = UncheckedCondition(condition)
        let holds = { await Task.detached { check.condition() }.value }
        for _ in 0..<Int(seconds * 100) {
            if await holds() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await holds()
    }

    /// Pasteboard reads for another thread: NSPasteboard isn't Sendable, but
    /// reading one from any thread is safe.
    private struct UncheckedCondition: @unchecked Sendable {
        let condition: () -> Bool
        init(_ condition: @escaping () -> Bool) { self.condition = condition }
    }

    private func image(side: Int) throws -> Data {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        return try #require(image.tiffRepresentation)
    }

    @Test func textArrivesInline() async {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        let link = await connect(local, remote)
        here.clearContents()
        here.setString("hello from here", forType: .string)
        await poll(local)
        #expect(await eventually { there.string(forType: .string) == "hello from here" })
        #expect(link.offers.count == 1)
        #expect(link.fetches == 0)
    }

    /// The offer only names a large type; its bytes go by fetch, before
    /// the copy is written there, so pasting never waits for the network.
    @Test func imagesAndLongTextAreFetched() async throws {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        let link = await connect(local, remote)
        let long = String(repeating: "long text ", count: 10_000)
        here.clearContents()
        let item = NSPasteboardItem()
        item.setString(long, forType: .string)
        item.setData(try image(side: 64), forType: .tiff)
        here.writeObjects([item])
        await poll(local)
        #expect(await eventually { there.types?.contains(.png) == true })
        #expect(link.fetches == 2)
        #expect(there.data(forType: .png) != nil)
        #expect(there.string(forType: .string) == long)
        #expect(link.fetches == 2)
        let offered = try #require(link.offers.first?.items.first)
        #expect(offered.inline.isEmpty)
        #expect(Set(offered.fetched.keys) == [NSPasteboard.PasteboardType.string.rawValue,
                                              NSPasteboard.PasteboardType.png.rawValue])
        #expect(offered.sizes?[NSPasteboard.PasteboardType.string.rawValue] == long.utf8.count)
    }

    /// Types over the prefetch limit cross only when something pastes them.
    @Test func largeTypesWaitForAPaste() async throws {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        let link = await connect(local, remote, rightPrefetch: .init(bytes: 0, wait: 1))
        here.clearContents()
        here.setData(try image(side: 64), forType: .tiff)
        await poll(local)
        #expect(await eventually { there.types?.contains(.png) == true })
        #expect(link.fetches == 0)
        #expect(there.data(forType: .png) != nil)
        #expect(link.fetches == 1)
    }

    /// On a local network a copy over the internet's limit is fetched
    /// first too, so pasting it never asks the main thread.
    @Test func localNetworksFetchLargeTypesFirst() async throws {
        let big = String(repeating: "0123456789", count: 1 << 20)
        for (prefetch, before) in [(SharedClipboard.Prefetch.localNetwork, 1), (.internet, 0)] {
            let here = pasteboard(), there = pasteboard()
            let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
            let link = await connect(local, remote, rightPrefetch: prefetch)
            here.clearContents()
            here.setString(big, forType: .string)
            await poll(local)
            // 10 MB across: a loaded CI runner took over the usual 2 s.
            #expect(await eventually(seconds: 15) { there.types?.contains(.string) == true })
            #expect(link.fetches == before)
            #expect(there.string(forType: .string) == big)
            #expect(link.fetches == 1)
        }
    }

    /// A stuck connection holds neither the copy nor a paste for long:
    /// the copy is written with promises, and a paste gives up.
    @Test func stuckFetchesDoNotHoldUpTheMainThread() async throws {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        await connect(local, remote, rightFetchHangs: true)
        here.clearContents()
        let item = NSPasteboardItem()
        item.setString("short", forType: .string)
        item.setData(try image(side: 64), forType: .tiff)
        here.writeObjects([item])
        await poll(local)
        #expect(await eventually { there.string(forType: .string) == "short" })
        let started = Date()
        #expect(there.data(forType: .png) == nil)
        #expect(Date().timeIntervalSince(started) < SharedClipboard.promiseTimeout + 1)
    }

    /// Two Macs connected both ways: each copy crosses once and stops.
    @Test func copiesDoNotComeBack() async {
        let one = pasteboard(), two = pasteboard()
        let first = SharedClipboard(pasteboard: one.name), second = SharedClipboard(pasteboard: two.name)
        let forward = await connect(first, second), backward = await connect(second, first)
        one.clearContents()
        one.setString("only once", forType: .string)
        await poll(first)
        #expect(await eventually { two.string(forType: .string) == "only once" })
        try? await Task.sleep(for: .milliseconds(100))
        let settled = forward.offers.count + backward.offers.count
        await poll(second)
        await poll(first)
        try? await Task.sleep(for: .milliseconds(100))
        // `first` offered it on both connections; `second` took the first to
        // arrive and passed it back on the other at most, where it stopped.
        #expect(settled <= 3)
        #expect(forward.offers.count + backward.offers.count == settled)
        #expect((forward.offers + backward.offers).allSatisfy { $0.origin == first.origin })
        #expect(one.string(forType: .string) == "only once")
    }

    /// A Mac between two others passes copies on, and serves fetches from the first.
    @Test func relaysThroughAMiddleMac() async throws {
        let a = pasteboard(), b = pasteboard(), c = pasteboard()
        let first = SharedClipboard(pasteboard: a.name), middle = SharedClipboard(pasteboard: b.name),
            last = SharedClipboard(pasteboard: c.name)
        await connect(first, middle)
        await connect(middle, last)
        a.clearContents()
        a.setData(try image(side: 32), forType: .tiff)
        await poll(first)
        #expect(await eventually { c.types?.contains(.png) == true })
        #expect(c.data(forType: .png) != nil)
        #expect(b.data(forType: .png) != nil)
    }

    @Test func sendsWhatIsThereWhenAsked() async {
        let here = pasteboard(), there = pasteboard()
        here.setString("copied before connecting", forType: .string)
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        await connect(local, remote, leftSendsCurrent: true)
        #expect(await eventually { there.string(forType: .string) == "copied before connecting" })
    }

    @Test func keepsPasswordsAndFilesLocal() async {
        let board = pasteboard(), other = pasteboard()
        let local = SharedClipboard(pasteboard: board.name), remote = SharedClipboard(pasteboard: other.name)
        let link = await connect(local, remote)
        board.clearContents()
        board.setString("secret", forType: .string)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        await poll(local)
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp") as NSURL])
        await poll(local)
        #expect(link.offers.isEmpty)
    }

    /// A fetch of an offer that's been replaced fails rather than serve the newer copy.
    @Test func staleFetchesFail() async throws {
        let board = pasteboard(), other = pasteboard()
        let local = SharedClipboard(pasteboard: board.name), remote = SharedClipboard(pasteboard: other.name)
        let link = await connect(local, remote)
        board.clearContents()
        board.setData(try image(side: 16), forType: .tiff)
        await poll(local)
        let old = try #require(link.offers.first)
        board.clearContents()
        board.setData(try image(side: 24), forType: .tiff)
        await poll(local)
        let peer = try #require(link.left)
        let data: Data? = await withCheckedContinuation { continuation in
            peer.provide(offerID: old.offerID, item: 0, type: NSPasteboard.PasteboardType.png.rawValue) {
                continuation.resume(returning: $0)
            }
        }
        #expect(data == nil)
    }

    /// A paste whose Mac has gone fails at once instead of waiting.
    @Test func pasteFailsWhenTheOtherMacIsGone() async throws {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        let link = await connect(local, remote, rightPrefetch: .init(bytes: 0, wait: 1))
        here.clearContents()
        here.setData(try image(side: 16), forType: .tiff)
        await poll(local)
        #expect(await eventually { there.types?.contains(.png) == true })
        link.left?.leave()
        local.waitUntilIdle()
        let started = Date()
        #expect(there.data(forType: .png) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    /// The pasteboard changing back to what was written here (Universal
    /// Clipboard, a viewer of this Mac) isn't a new copy.
    @Test func sameContentsAgainAreNotACopy() async {
        let here = pasteboard(), there = pasteboard()
        let local = SharedClipboard(pasteboard: here.name), remote = SharedClipboard(pasteboard: there.name)
        let link = await connect(local, remote)
        here.clearContents()
        here.setString("round trip", forType: .string)
        await poll(local)
        #expect(await eventually { there.string(forType: .string) == "round trip" })
        there.clearContents()
        there.setString("round trip", forType: .string)
        await poll(remote)
        here.clearContents()
        here.setString("round trip", forType: .string)
        await poll(local)
        remote.waitUntilIdle()
        #expect(link.offers.count == 1)
    }

    /// AppKit uses the NSPasteboard object on the main thread while the
    /// clipboard reads on its queue; sharing that object between threads crashed.
    @Test func readsWhileTheMainThreadUsesThePasteboard() async throws {
        let board = pasteboard()
        let reference = try #require(ClipboardReference(name: board.name))
        let reader = Task.detached {
            var reads = 0
            for _ in 0..<2000 where ClipboardReference.queue.sync(execute: { SharedClipboard.read(reference) }) != nil {
                reads += 1
            }
            return reads
        }
        for index in 0..<2000 {
            board.clearContents()
            board.setString("copy \(index)", forType: .string)
            _ = board.pasteboardItems?.first?.string(forType: .string)
        }
        #expect(await reader.value >= 0)
    }
}
