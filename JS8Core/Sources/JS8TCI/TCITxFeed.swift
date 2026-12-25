/// The transmit audio of one transmission, handed to a TCI server as it asks for it. The first
/// request fixes the place by the clock, so the payload starts on its JS8 slot; every later request
/// goes on from where the last one ended.
public struct TCITxFeed: Sendable {
    /// No request gets more than this, so a hostile length cannot exhaust memory.
    static let maxFramesPerRequest = 1 << 20

    private let payload: [Float]
    private let payloadStart: Double
    private let tail: Double
    private let tailFrames: Int
    private let loops: Bool
    private let outputDelay: Double
    /// The frame of the payload that is handed over next; negative before the payload starts.
    private var cursor: Int?

    public let rate: Double
    /// The payload and tail have been handed over; never true when the payload loops. A feed with
    /// no usable rate has nothing to hand over and is finished from the start.
    public private(set) var isFinished: Bool
    public private(set) var framesHandedOver = 0

    /// `payloadStart` is UTC seconds, `tail` is seconds of silence after the payload, and
    /// `outputDelay` is how long after a request its first frame goes on the air.
    public init(payload: [Float], payloadStart: Double, rate: Double, tail: Double,
                loops: Bool = false, outputDelay: Double = 0) {
        self.payload = payload
        self.payloadStart = payloadStart
        self.rate = rate
        self.tail = tail.isFinite ? max(0, tail) : 0
        self.loops = loops
        self.outputDelay = outputDelay
        let usable = rate > 0 && rate.isFinite
        tailFrames = usable ? max(0, Int(exactly: (self.tail * rate).rounded()) ?? 0) : 0
        isFinished = !usable
    }

    /// When the tail has been played, in UTC seconds.
    public var end: Double {
        let duration = rate > 0 && rate.isFinite ? Double(payload.count) / rate : 0
        return payloadStart + duration + tail
    }

    /// The next `frames` mono frames, with the payload scaled by `level`. `now` is read by the
    /// first request only.
    public mutating func next(_ frames: Int, now: Double, level: Float) -> [Float] {
        let count = min(max(0, frames), Self.maxFramesPerRequest)
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        framesHandedOver = Self.saturatingSum(framesHandedOver, count)
        guard rate > 0, rate.isFinite else { return out }

        // A clock that gives no frame number counts as long before the payload.
        let start = cursor ?? Int(exactly: ((now + outputDelay - payloadStart) * rate).rounded()) ?? Int.min
        if !payload.isEmpty {
            for i in 0..<count {
                let position = Self.saturatingSum(start, i)
                if position >= 0, loops || position < payload.count {
                    out[i] = payload[position % payload.count] * level
                }
            }
        }
        let next = Self.saturatingSum(start, count)
        cursor = next
        if !loops, next >= Self.saturatingSum(payload.count, tailFrames) { isFinished = true }
        return out
    }

    /// `a + b` held at `Int.max`; `b` is never negative here.
    private static func saturatingSum(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }
}
