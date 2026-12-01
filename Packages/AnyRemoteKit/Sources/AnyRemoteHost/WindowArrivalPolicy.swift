import Darwin

/// Routes newly arrived windows for one session without querying displays.
struct WindowArrivalPolicy {
    enum Destination {
        case openForViewer
        case sendHomeIfVirtual
        case ignore
    }

    let sessionID: UInt32
    let hasWindowStream: Bool
    let hasDisplayStream: Bool

    func destination(pid: pid_t, actor: AppActor?, launchPID: pid_t?, successorPID: pid_t?) -> Destination {
        if pid == launchPID { return .openForViewer }
        // Keep a desktop app on its display, even if the same session also
        // has window mirrors. Other viewers leave its windows there too.
        if case .desktopViewer = actor { return .ignore }
        let desktopOnly = hasDisplayStream && !hasWindowStream
        if !desktopOnly, pid == successorPID || actor == .viewer(sessionID) { return .openForViewer }
        if case let .viewer(owner) = actor, owner != sessionID { return .ignore }
        // The tracker still rescues eligible windows from window-mode
        // virtual displays, even if this session has no window mirrors.
        return .sendHomeIfVirtual
    }
}
