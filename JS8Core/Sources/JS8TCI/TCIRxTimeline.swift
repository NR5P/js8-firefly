/// Places each block of receive audio in UTC time. The decoder indexes audio by time, so blocks
/// are laid end to end by their `count`, and the arrival time is used only when the stream starts
/// (again) or has drifted from the clock.
public struct TCIRxTimeline: Sendable {
    public struct Placement: Equatable, Sendable {
        public let time: Double          // UTC seconds of the first sample to write, silence included
        public let silenceFrames: Int    // frames of silence to write before the block, at the block's rate

        public init(time: Double, silenceFrames: Int) {
            self.time = time
            self.silenceFrames = silenceFrames
        }
    }

    private let maxLostBlocks: Int
    private let maxDrift: Double
    private var last: (count: UInt32, end: Double)?

    public init(maxLostBlocks: Int = TCI.maxLostBlocks, maxDrift: Double = TCI.maxDrift) {
        self.maxLostBlocks = maxLostBlocks
        self.maxDrift = maxDrift
    }

    /// `arrival` is when the block's last sample came in. A block with no frames or no usable rate
    /// is not placed: the result is the current end and the timeline does not change.
    public mutating func place(count: UInt32, frames: Int, rate: Double, arrival: Double) -> Placement {
        guard frames > 0, rate > 0, rate.isFinite else {
            return Placement(time: last?.end ?? arrival, silenceFrames: 0)
        }
        let duration = Double(frames) / rate
        if let last, let silence = silenceFrames(step: Int64(count) - Int64(last.count), frames: frames) {
            let end = last.end + Double(silence) / rate + duration
            if abs(end - arrival) <= maxDrift {
                self.last = (count, end)
                return Placement(time: last.end, silenceFrames: silence)
            }
        }
        last = (count, arrival)
        return Placement(time: arrival - duration, silenceFrames: 0)
    }

    public mutating func reset() {
        last = nil
    }

    /// The silence that stands in for the blocks lost before this one, or nil when the step in
    /// `count` is not one that continues the stream.
    private func silenceFrames(step: Int64, frames: Int) -> Int? {
        guard step >= 1, step <= maxLostBlocks else { return nil }
        let (silence, overflow) = Int(step - 1).multipliedReportingOverflow(by: frames)
        return overflow ? nil : silence
    }
}
