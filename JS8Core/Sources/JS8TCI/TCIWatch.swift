/// Judges whether a TCI server has gone quiet. It never reads a clock: every
/// time is passed in, in seconds.
public struct TCIWatch: Sendable {
    public enum Verdict: Equatable, Sendable { case ok, noReady, silent, noTxRequest }

    private var openedAt: Double?
    private var readyAt: Double?
    private var lastHeard: Double?
    private var keyedAt: Double?        // nil when not keyed
    private var lastTxRequest: Double?
    private var unkeyedAt: Double?

    public init() {}

    /// The connection attempt began. Nothing from an earlier one is kept.
    public mutating func opened(now: Double) {
        self = TCIWatch()
        openedAt = now
    }

    public mutating func ready(now: Double) { readyAt = now }

    /// Anything at all from the server.
    public mutating func heard(now: Double) { lastHeard = now }

    public mutating func keyed(now: Double) { keyedAt = now }

    /// A TX_CHRONO frame: the server asked for transmit audio.
    public mutating func txRequest(now: Double) { lastTxRequest = now }

    public mutating func unkeyed(now: Double) {
        keyedAt = nil
        unkeyedAt = now
    }

    public func check(now: Double) -> Verdict {
        guard let openedAt else { return .ok }
        if readyAt == nil, now - openedAt >= TCI.readyTimeout { return .noReady }
        // While keyed the server may send nothing but its requests for audio,
        // so those are what is waited for and silence is not judged.
        if let keyedAt {
            return now - max(keyedAt, lastTxRequest ?? keyedAt) >= TCI.txRequestTimeout ? .noTxRequest : .ok
        }
        guard let readyAt else { return .ok }
        let quietSince = max(readyAt, lastHeard ?? readyAt, unkeyedAt ?? readyAt)
        return now - quietSince >= TCI.silenceTimeout ? .silent : .ok
    }
}

/// How long to wait before connecting again.
public enum TCIBackoff {
    /// Seconds to wait before the given attempt, counted from 1.
    public static func delay(attempt: Int) -> Double {
        switch attempt {
        case ...1: return 2
        case 2: return 4
        case 3: return 8
        case 4: return 16
        default: return 30
        }
    }
}
