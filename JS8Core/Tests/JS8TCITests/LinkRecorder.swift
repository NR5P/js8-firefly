import Foundation
import XCTest
@testable import JS8TCI

/// A `TCILink` with everything it calls back collected, in order.
final class LinkRecorder: @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case state(TCILink.State), frequency(UInt64), trx(Bool), audio, cutShort(String)
    }

    let link: TCILink
    let events = Box<[Event]>([])
    let audio = Box<[TCILink.Audio]>([])

    init(_ target: TCILink.Target, setDataMode: Bool = false,
         clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        link = TCILink(target: target, setDataMode: setDataMode, clock: clock)
        link.onState = { [events] state in events.update { $0.append(.state(state)) } }
        link.onFrequency = { [events] hz in events.update { $0.append(.frequency(hz)) } }
        link.onTrx = { [events] on in events.update { $0.append(.trx(on)) } }
        link.onTxCutShort = { [events] why in events.update { $0.append(.cutShort(why)) } }
        link.onAudio = { [events, audio] block in
            audio.update { $0.append(block) }
            events.update { $0.append(.audio) }
        }
    }

    var states: [TCILink.State] {
        events.value.compactMap { if case .state(let state) = $0 { return state } else { return nil } }
    }

    var cuts: [String] {
        events.value.compactMap { if case .cutShort(let why) = $0 { return why } else { return nil } }
    }

    /// Whether `event` comes within `timeout`, counting only what follows the first `after` events.
    func hears(_ event: Event, after: Int = 0, within timeout: Double = 5) -> Bool {
        waitUntil(timeout) { events.value.dropFirst(after).contains(event) }
    }

    /// Opens the link and waits until it is connected.
    func connect(file: StaticString = #filePath, line: UInt = #line) {
        link.open()
        XCTAssertTrue(hears(.state(.connected)), "\(states)", file: file, line: line)
    }
}

/// Looks every 5 ms whether `condition` holds, for at most `timeout` seconds.
func waitUntil(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    while !condition() {
        guard ProcessInfo.processInfo.systemUptime < end else { return false }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return true
}

extension TCITxFeed {
    /// A tone level that never ends.
    static func looping(rate: Double) -> TCITxFeed {
        TCITxFeed(payload: [Float](repeating: 0.5, count: Int(rate)), payloadStart: Date().timeIntervalSince1970,
                  rate: rate, tail: 0, loops: true)
    }
}
