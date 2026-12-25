import XCTest
@testable import JS8TCI

/// The link against Link705's own server code. One connection at a time: each test closes its link.
final class TCILinkBenchTests: XCTestCase {
    private var opened: [LinkRecorder] = []

    override func tearDown() {
        opened.forEach { $0.link.close() }
        opened = []
    }

    private func recorder(_ port: UInt16) -> LinkRecorder {
        let r = LinkRecorder(.host("127.0.0.1", port))
        opened.append(r)
        return r
    }

    private func connected(_ port: UInt16? = nil) throws -> LinkRecorder {
        let r = recorder(try port ?? Bench.port())
        r.connect()
        return r
    }

    private var now: Double { Date().timeIntervalSince1970 }

    func testConnectsAndReportsTheRadio() throws {
        let r = try connected()
        XCTAssertEqual(r.states, [.connecting, .connected])
        XCTAssertTrue(r.hears(.frequency(7_074_000)))
        XCTAssertTrue(r.link.canTransmit)
    }

    func testFrequencyGoesThereAndBack() throws {
        let r = try connected()
        r.link.setFrequency(7_078_000)
        XCTAssertTrue(r.hears(.frequency(7_078_000)))
        setBack(r)
    }

    func testARefusedFrequencyIsReadBack() throws {
        let r = try connected()
        r.link.setFrequency(7_078_000)
        XCTAssertTrue(r.hears(.frequency(7_078_000)))
        r.link.setFrequency(144_200_000)
        Thread.sleep(forTimeInterval: 1.15)
        let before = r.events.value.count
        XCTAssertTrue(r.hears(.frequency(7_078_000), after: before, within: 1.85))
        XCTAssertFalse(r.events.value.contains(.frequency(144_200_000)))
        setBack(r)
    }

    private func setBack(_ r: LinkRecorder) {
        let before = r.events.value.count
        r.link.setFrequency(7_074_000)
        XCTAssertTrue(r.hears(.frequency(7_074_000), after: before))
    }

    func testReceiveAudioIsContinuous() throws {
        let r = try connected()
        Thread.sleep(forTimeInterval: 1.5)
        r.link.close()
        let blocks = r.audio.value
        XCTAssertGreaterThanOrEqual(blocks.count, 20)
        XCTAssertTrue(blocks.allSatisfy { $0.rate == 48000 })
        XCTAssertTrue(blocks.allSatisfy { $0.samples.allSatisfy { abs($0 - 0.25) <= 0.01 } })
        for (a, b) in zip(blocks, blocks.dropFirst()) {
            XCTAssertEqual(b.time, a.time + Double(a.samples.count) / a.rate, accuracy: 1e-6)
        }
        XCTAssertEqual(r.link.streamRate, 48000)
    }

    func testATransmissionIsFedAndEnds() throws {
        let r = try connected()
        let rate = r.link.streamRate
        r.link.prepare(TCITxFeed(payload: [Float](repeating: 0.5, count: Int(0.6 * rate)), payloadStart: now + 0.4,
                                 rate: rate, tail: 0.1))
        let before = r.events.value.count
        r.link.key(true)
        XCTAssertTrue(r.hears(.trx(true), after: before))
        XCTAssertTrue(waitUntil(3) { !r.link.isFeeding(now: now) })
        XCTAssertGreaterThanOrEqual(r.link.txFramesSent, Int(0.6 * 48000))
        let keyed = r.events.value.count
        r.link.key(false)
        XCTAssertTrue(r.hears(.trx(false), after: keyed))
        let unkeyed = r.events.value.count
        XCTAssertTrue(r.hears(.audio, after: unkeyed, within: 3))
        XCTAssertEqual(r.cuts, [])
    }

    func testCloseWhileKeyedUnkeys() throws {
        let first = try connected()
        first.link.prepare(.looping(rate: first.link.streamRate))
        first.link.key(true)
        XCTAssertTrue(first.hears(.trx(true)))
        first.link.close()

        let second = try connected()
        XCTAssertEqual(second.events.value.first { if case .trx = $0 { return true } else { return false } }, .trx(false))
    }

    func testTheServersKeyLimitIsReported() throws {
        guard let text = ProcessInfo.processInfo.environment["TCI_BENCH_SHORT_PORT"], let port = UInt16(text) else {
            throw XCTSkip("set TCI_BENCH_SHORT_PORT to a running tools/tcibench/bench.py --max-tx 2")
        }
        let r = try connected(port)
        r.link.prepare(.looping(rate: r.link.streamRate))
        r.link.key(true)
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.stoppedTransmission), within: 4), "\(r.cuts)")
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertEqual(r.states.last, .connected)
    }

    func testARefusalFails() throws {
        let r = recorder(try Bench.port(1))
        r.link.open()
        XCTAssertTrue(waitUntil(6) { r.states.count == 2 })
        guard case .failed(let message) = r.states.last else { return XCTFail("\(r.states)") }
        XCTAssertTrue(message.contains("radio"), message)
        XCTAssertFalse(r.states.contains(.connected))
    }

    func testNoServerFailsWithMessage() {
        let r = recorder(9)
        r.link.open()
        XCTAssertTrue(r.hears(.state(.failed(TCIMessage.noAnswer("127.0.0.1:9"))), within: 6), "\(r.states)")
    }
}
