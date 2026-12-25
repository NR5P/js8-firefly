import XCTest
@testable import JS8TCI

final class TCIRxTimelineTests: XCTestCase {
    private let d = 2048.0 / 48000

    func testFirstBlockIsPlacedFromItsArrival() {
        var t = TCIRxTimeline()
        XCTAssertEqual(t.place(count: 0, frames: 2048, rate: 48000, arrival: 1000), .init(time: 1000 - d, silenceFrames: 0))
    }

    func testJitterDoesNotMoveTheTimeline() {
        var t = TCIRxTimeline(); let first = t.place(count: 0, frames: 2048, rate: 48000, arrival: 1000).time
        let second = t.place(count: 1, frames: 2048, rate: 48000, arrival: 1000 + d + 0.09)
        XCTAssertEqual(second.time, first + d, accuracy: 1e-9); XCTAssertEqual(second.silenceFrames, 0)
    }

    func testLostBlocksBecomeSilence() {
        var t = TCIRxTimeline(); let first = t.place(count: 5, frames: 2048, rate: 48000, arrival: 1000).time
        let p = t.place(count: 8, frames: 2048, rate: 48000, arrival: 1000 + 3 * d)
        XCTAssertEqual(p.silenceFrames, 2 * 2048); XCTAssertEqual(p.time, first + d, accuracy: 1e-9)
        let next = t.place(count: 9, frames: 2048, rate: 48000, arrival: 1000 + 4 * d)
        XCTAssertEqual(next.time, first + 4 * d, accuracy: 1e-9)
    }

    func testACountThatStartsAgainIsNotALoss() {
        var t = TCIRxTimeline(); _ = t.place(count: 37, frames: 2048, rate: 48000, arrival: 1000)
        XCTAssertEqual(t.place(count: 0, frames: 2048, rate: 48000, arrival: 1012), .init(time: 1012 - d, silenceFrames: 0))
        XCTAssertEqual(t.place(count: 0, frames: 2048, rate: 48000, arrival: 1013).silenceFrames, 0)   // the same count twice
    }

    func testAJumpOfMoreThanFiftyStartsAfresh() {
        var t = TCIRxTimeline(); _ = t.place(count: 0, frames: 2048, rate: 48000, arrival: 1000)
        XCTAssertEqual(t.place(count: 51, frames: 2048, rate: 48000, arrival: 1000 + d), .init(time: 1000, silenceFrames: 0))
        var u = TCIRxTimeline(); _ = u.place(count: 0, frames: 2048, rate: 48000, arrival: 1000)
        XCTAssertEqual(u.place(count: 50, frames: 2048, rate: 48000, arrival: 1000 + 50 * d).silenceFrames, 49 * 2048)
    }

    func testDriftPastTheLimitIsPutRight() {
        var t = TCIRxTimeline(); var arrival = 1000.0; var last = t.place(count: 0, frames: 2048, rate: 48000, arrival: arrival)
        for c in 1...40 {                      // each block arrives 10 ms later than its length accounts for
            arrival += d + 0.010
            last = t.place(count: UInt32(c), frames: 2048, rate: 48000, arrival: arrival)
        }
        XCTAssertLessThanOrEqual(abs(last.time + d - arrival), 0.25 + 1e-6)
    }

    func testReset() {
        var t = TCIRxTimeline(); _ = t.place(count: 3, frames: 2048, rate: 48000, arrival: 1000); t.reset()
        XCTAssertEqual(t.place(count: 4, frames: 2048, rate: 48000, arrival: 2000), .init(time: 2000 - d, silenceFrames: 0))
    }

    func testABlockWithNothingToPlaceChangesNothing() {
        var t = TCIRxTimeline()
        XCTAssertEqual(t.place(count: 0, frames: 0, rate: 48000, arrival: 999), .init(time: 999, silenceFrames: 0))
        let first = t.place(count: 0, frames: 2048, rate: 48000, arrival: 1000).time
        for (frames, rate) in [(0, 48000), (-1, 48000), (Int.min, 48000), (2048, 0), (2048, -48000), (2048, .nan), (2048, .infinity)] {
            XCTAssertEqual(t.place(count: 9, frames: frames, rate: rate, arrival: 1001), .init(time: first + d, silenceFrames: 0))
        }
        XCTAssertEqual(t.place(count: 1, frames: 2048, rate: 48000, arrival: 1000 + d).time, first + d, accuracy: 1e-9)
    }

    func testSilenceTooLongToCountStartsAfresh() {
        var t = TCIRxTimeline(); _ = t.place(count: .max - 50, frames: 2048, rate: 48000, arrival: 1000)
        XCTAssertEqual(t.place(count: .max, frames: Int.max, rate: 48000, arrival: 1001).silenceFrames, 0)
        XCTAssertEqual(t.place(count: 0, frames: 2048, rate: 48000, arrival: 1002), .init(time: 1002 - d, silenceFrames: 0))
    }
}
