import Foundation

/// One viewer's video bit rate for one stream, adapted to its once-a-second
/// receiver reports. The stream runs at the lowest of its viewers' rates.
///
/// - A lost frame cuts the rate to 3/4, once per round of reports: every
///   strip of a desktop reports each second, and one loss seen by all four
///   used to cut four times (to a third) at once, which then held recovery
///   keyframes back for longer (`HEVCEncoder.requestRecoveryKeyframe`).
/// - So does a queue in the network (`congestedQueuing` or more): the link
///   carries less than is sent, without losing anything yet. After such a cut
///   the queue takes a while to drain, so for `drainTime` further delay
///   reports don't cut again; loss still does. Every strip of a desktop
///   reports, so the hold is by time rather than by report.
/// - Four clean rounds in a row raise it by 10%. A report that shows some
///   queuing (`risingQueuing`) isn't clean: the link is near its limit. A
///   round is clean when any report in it saw frames and none saw trouble,
///   so a desktop whose first strip doesn't change still raises its rate.
struct ViewerRateControl {
    var bitRate: Int
    private var cleanReports = 0
    private var lastDelayCutNanos: UInt64?
    private var lastLossCutNanos: UInt64?
    /// The last report that saw loss or queuing, and the last clean round counted.
    private var lastTroubleNanos: UInt64?
    private var lastCleanNanos: UInt64?

    static let congestedQueuing: Double = 30
    static let risingQueuing: Double = 10
    static let drainTime: UInt64 = 2_000_000_000
    static let cleanReportsToRaise = 4
    /// Reports closer together than this are one round (the strips of a
    /// desktop report together, once a second).
    static let round: UInt64 = 500_000_000

    init(bitRate: Int) {
        self.bitRate = bitRate
    }

    mutating func report(received: UInt32, dropped: UInt32, queuingMilliseconds: Double?,
                         floor: Int, ceiling: Int, now: UInt64) {
        let queuing = queuingMilliseconds ?? 0
        let since = { (time: UInt64?) in time.map { now >= $0 ? now - $0 : 0 } ?? .max }
        if dropped > 0 {
            lastTroubleNanos = now
            cleanReports = 0
            if since(lastLossCutNanos) >= Self.round {
                cut(floor: floor)
                lastLossCutNanos = now
            }
        } else if queuing >= Self.congestedQueuing {
            lastTroubleNanos = now
            cleanReports = 0
            if since(lastDelayCutNanos) >= Self.drainTime {
                cut(floor: floor)
                lastDelayCutNanos = now
            }
        } else if queuing >= Self.risingQueuing {
            lastTroubleNanos = now
            cleanReports = 0
        } else if received > 0, since(lastCleanNanos) >= Self.round, since(lastTroubleNanos) >= Self.round {
            lastCleanNanos = now
            cleanReports += 1
            if cleanReports >= Self.cleanReportsToRaise {
                bitRate = min(ceiling, bitRate + bitRate / 10)
                cleanReports = 0
            }
        }
        bitRate = min(bitRate, ceiling)
    }

    private mutating func cut(floor: Int) {
        bitRate = max(floor, bitRate * 3 / 4)
        cleanReports = 0
    }
}
