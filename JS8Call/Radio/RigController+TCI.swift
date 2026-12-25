import Foundation
import JS8TCI

/// TCI as a rig connection: owns the link, and connects again when it is lost.
extension RigController {
    var tciCanTransmit: Bool { isConnected && tciLink?.canTransmit == true }

    /// The sample rate transmit audio is asked for at.
    var tciStreamRate: Double { tciLink?.streamRate ?? 48000 }

    /// Does nothing while suspended; `tciResume()` connects then.
    func connectTCI() {
        releaseTCILink()
        guard !tciSuspended else { return }
        guard let target = settings.tciTarget else {
            tciApply(.error(TCIMessage.nothingChosen))
            return
        }
        holdTCIActivity(true)
        let link = TCILink(target: target, setDataMode: settings.setDataModeOnConnect, clock: tciClock, level: tciLevel)
        link.onAudio = onTCIAudio
        link.onState = onMain(from: link) { $0.tciChanged(to: $1) }
        link.onFrequency = onMain(from: link) { $0.tciReport(frequency: $1) }
        link.onTrx = onMain(from: link) { rig, on in
            rig.tciReport(ptt: on)
            // Not from the greeting of a new connection: that is before the radio was told again.
            if !on, rig.isConnected, rig.tciLink?.isKeyed == false { rig.tciMayBeKeyed = false }
        }
        link.onTxCutShort = onMain(from: link) { rig, reason in
            rig.tciReport(ptt: false)
            rig.onTCIBreak?(reason)
        }
        tciLink = link
        link.open()
    }

    /// Closes the link, which unkeys the radio first when keyed, and gives up any retry.
    func disconnectTCI() {
        tciAttempt = 0
        holdTCIActivity(false)
        let hadLink = tciLink != nil
        releaseTCILink()
        if hadLink { onTCIChange?() }
    }

    /// Remembers a keying until the server says that it has ended.
    func tciKey(_ on: Bool) {
        tciLink?.key(on)
        if tciLink?.isKeyed == true { tciMayBeKeyed = true }
    }

    /// While a link is wanted, also between two attempts, the Mac must not sleep nor slow the app's
    /// timers down when its window is covered. The running audio engines see to that with a sound card.
    private func holdTCIActivity(_ on: Bool) {
        #if os(macOS)
        if on, tciActivity == nil {
            tciActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "TCI radio link")
        } else if !on, let activity = tciActivity {
            ProcessInfo.processInfo.endActivity(activity)
            tciActivity = nil
        }
        #endif
    }

    /// What the next transmission is fed from; nil when it is over.
    func tciPrepare(_ feed: TCITxFeed?) { tciLink?.prepare(feed) }

    /// The feed has not been played to its end; `now` is UTC seconds.
    func tciIsFeeding(now: Double) -> Bool { tciLink?.isFeeding(now: now) ?? false }

    /// The clock that receive audio is placed by was set forward or back.
    func tciClockChanged() { tciLink?.restartReceiveTimeline() }

    /// The app leaves the screen: closes the link and stays off until `tciResume()`.
    func tciSuspend() {
        guard connection == .tci else { return }
        tciSuspended = true
        disconnect()
    }

    /// The app is back on the screen.
    func tciResume() {
        guard tciSuspended else { return }
        tciSuspended = false
        if connection == .tci { connectTCI() }
    }

    /// Leaves nothing behind that could connect or call back.
    private func releaseTCILink() {
        tciRetry?.cancel()
        tciRetry = nil
        let link = tciLink
        tciLink = nil
        link?.close()
    }

    /// A link callback that hands over to the main actor, never waiting for it: `close()` waits for
    /// the callback. What comes from a link that has been let go is ignored.
    private func onMain<Value: Sendable>(
        from link: TCILink, _ action: @escaping @MainActor @Sendable (RigController, Value) -> Void
    ) -> @Sendable (Value) -> Void {
        { [weak self, weak link] value in
            DispatchQueue.main.async {
                guard let self, let link, self.tciLink === link else { return }
                action(self, value)
            }
        }
    }

    private func tciChanged(to state: TCILink.State) {
        switch state {
        case .connecting:
            tciApply(.connecting)
        case .connected:
            tciAttempt = 0
            tciApply(.connected)
            // An earlier connection ended before the server said that the radio is unkeyed. Until it does,
            // every new connection tells it again, as this one may be lost too.
            if tciMayBeKeyed { tciLink?.key(false) }
            onTCIChange?()
        case .failed(let message):
            tciFailed(message)
        }
    }

    private func tciFailed(_ message: String) {
        let failed = tciLink
        tciReport(ptt: false)
        if isConnected { onTCIBreak?(message) }
        // Whoever was told may have disconnected or connected anew.
        guard tciLink === failed else { return }
        releaseTCILink()
        tciApply(.error(message))
        if !tciSuspended, connection == .tci { retryTCI() }
        onTCIChange?()
    }

    private func retryTCI() {
        tciAttempt += 1
        let retry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.connectTCI() }
        }
        tciRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + TCIBackoff.delay(attempt: tciAttempt), execute: retry)
    }
}
