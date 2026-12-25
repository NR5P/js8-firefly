import XCTest
@testable import JS8TCI

final class TCIWatchTests: XCTestCase {
    func testReadyTimeout() {
        var w = TCIWatch(); XCTAssertEqual(w.check(now: 99), .ok)
        w.opened(now: 100); w.heard(now: 104)
        XCTAssertEqual(w.check(now: 104.9), .ok); XCTAssertEqual(w.check(now: 105), .noReady)
    }

    func testSilence() {
        var w = TCIWatch(); w.opened(now: 100); w.ready(now: 101)
        XCTAssertEqual(w.check(now: 103.9), .ok); XCTAssertEqual(w.check(now: 104), .silent)
        w.heard(now: 104); XCTAssertEqual(w.check(now: 106.9), .ok); XCTAssertEqual(w.check(now: 107), .silent)
    }

    func testKeyedWaitsForARequestNotForSound() {
        var w = TCIWatch(); w.opened(now: 100); w.ready(now: 101); w.keyed(now: 110)
        XCTAssertEqual(w.check(now: 110.9), .ok); XCTAssertEqual(w.check(now: 111), .noTxRequest)
        w.txRequest(now: 111); XCTAssertEqual(w.check(now: 111.9), .ok); XCTAssertEqual(w.check(now: 112), .noTxRequest)
    }

    func testAfterUnkeyTheSilenceClockStartsAgain() {
        var w = TCIWatch(); w.opened(now: 100); w.ready(now: 101); w.keyed(now: 110); w.txRequest(now: 124.5); w.unkeyed(now: 125)
        XCTAssertEqual(w.check(now: 127.9), .ok); XCTAssertEqual(w.check(now: 128), .silent)
    }

    func testANewAttemptForgetsTheLastConnection() {
        var w = TCIWatch(); w.opened(now: 100); w.ready(now: 101); w.keyed(now: 110)
        w.opened(now: 200)
        XCTAssertEqual(w.check(now: 204.9), .ok); XCTAssertEqual(w.check(now: 205), .noReady)
    }

    func testBackoff() {
        XCTAssertEqual((0...7).map { TCIBackoff.delay(attempt: $0) }, [2, 2, 4, 8, 16, 30, 30, 30])
    }

    func testBackoffTakesAnyAttempt() {
        XCTAssertEqual(TCIBackoff.delay(attempt: .min), 2); XCTAssertEqual(TCIBackoff.delay(attempt: .max), 30)
    }
}
