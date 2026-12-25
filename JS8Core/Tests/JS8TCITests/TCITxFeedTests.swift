import XCTest
@testable import JS8TCI

final class TCITxFeedTests: XCTestCase {
    private let payload = (1...10).map { Float($0) / 10 }

    private func feed() -> TCITxFeed {
        TCITxFeed(payload: payload, payloadStart: 100, rate: 1000, tail: 0.005)
    }

    func testSilenceThenThePayloadOnTime() {
        var f = feed()
        XCTAssertEqual(f.next(4, now: 99.998, level: 1), [0, 0, 0.1, 0.2])
        XCTAssertEqual(f.next(4, now: 555, level: 1), [0.3, 0.4, 0.5, 0.6])          // the clock is read once only
        XCTAssertEqual(f.framesHandedOver, 8)
    }

    func testALateFirstRequestStartsInsideThePayload() {
        var f = feed(); XCTAssertEqual(f.next(3, now: 100.003, level: 1), [0.4, 0.5, 0.6])
    }

    func testLevel() {
        var f = feed(); XCTAssertEqual(f.next(2, now: 100, level: 0.5), [0.05, 0.1])
    }

    func testFinishedOnlyAfterTheTail() {
        var f = feed(); _ = f.next(10, now: 100, level: 1); XCTAssertFalse(f.isFinished)
        XCTAssertEqual(f.next(4, now: 0, level: 1), [0, 0, 0, 0]); XCTAssertFalse(f.isFinished)
        _ = f.next(1, now: 0, level: 1); XCTAssertTrue(f.isFinished)
        XCTAssertEqual(f.next(3, now: 0, level: 1), [0, 0, 0])
        XCTAssertEqual(f.end, 100.015, accuracy: 1e-9)
    }

    func testLoopingNeverFinishes() {
        var f = TCITxFeed(payload: [0.1, 0.2, 0.3], payloadStart: 100, rate: 1000, tail: 0, loops: true)
        XCTAssertEqual(f.next(8, now: 99.999, level: 1), [0, 0.1, 0.2, 0.3, 0.1, 0.2, 0.3, 0.1]); XCTAssertFalse(f.isFinished)
    }

    func testOutputDelayMovesThePlaceForward() {
        var f = TCITxFeed(payload: payload, payloadStart: 100, rate: 1000, tail: 0, outputDelay: 0.002)
        XCTAssertEqual(f.next(2, now: 100, level: 1), [0.3, 0.4])
    }

    func testOddRequests() {
        var f = feed(); XCTAssertEqual(f.next(0, now: 100, level: 1), []); XCTAssertEqual(f.next(-5, now: 100, level: 1), [])
        var empty = TCITxFeed(payload: [], payloadStart: 100, rate: 1000, tail: 0); XCTAssertEqual(empty.next(2, now: 100, level: 1), [0, 0])
        XCTAssertTrue(empty.isFinished)
    }

    func testAnEmptyRequestDoesNotFixThePlace() {
        var f = feed(); _ = f.next(0, now: 50, level: 1)
        XCTAssertEqual(f.next(2, now: 100, level: 1), [0.1, 0.2])
    }

    func testAClockThatCannotBePlacedGivesSilence() {
        for now in [Double.nan, .infinity, -.infinity, 1e300, -1e300] {
            var f = feed()
            XCTAssertEqual(f.next(3, now: now, level: 1), [0, 0, 0])
            XCTAssertEqual(f.next(3, now: 100, level: 1), [0, 0, 0])
            XCTAssertFalse(f.isFinished)
        }
    }

    func testAnUnusableRateIsSilentAndFinished() {
        for rate in [0, -1000, Double.nan, .infinity] {
            var f = TCITxFeed(payload: payload, payloadStart: 100, rate: rate, tail: 0.005, loops: true)
            XCTAssertTrue(f.isFinished)
            XCTAssertEqual(f.next(3, now: 100, level: 1), [0, 0, 0])
            XCTAssertEqual(f.end, 100.005, accuracy: 1e-9)
        }
    }

    func testExtremeNumbersDoNotTrap() {
        var late = feed()
        XCTAssertEqual(late.next(3, now: 9e15, level: 1), [0, 0, 0])      // the cursor is close to Int.max
        XCTAssertEqual(late.next(3, now: 100, level: 1), [0, 0, 0]); XCTAssertTrue(late.isFinished)
        for tail in [Double.nan, .infinity, -1, 1e300] {
            var f = TCITxFeed(payload: payload, payloadStart: 100, rate: 1000, tail: tail)
            _ = f.next(10, now: 100, level: 1); XCTAssertTrue(f.isFinished)
        }
    }

    func testARunawayRequestIsCapped() {
        var f = feed()
        XCTAssertEqual(f.next(.max, now: 100, level: 1).count, TCITxFeed.maxFramesPerRequest)
    }
}
