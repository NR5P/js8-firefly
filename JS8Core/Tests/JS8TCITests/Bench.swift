import Foundation
import Network
import XCTest

/// The running `tools/tcibench/bench.py`, as named by `TCI_BENCH_PORT`.
enum Bench {
    /// `TCI_BENCH_PORT` plus the offset: 0 is a working radio, 1 one that does
    /// not answer (503), 2 one that refuses every client (403).
    static func port(_ offset: UInt16 = 0) throws -> UInt16 {
        guard let text = ProcessInfo.processInfo.environment["TCI_BENCH_PORT"], let base = UInt16(text) else {
            throw XCTSkip("set TCI_BENCH_PORT to a running tools/tcibench/bench.py")
        }
        return base + offset
    }

    static func endpoint(_ offset: UInt16 = 0) throws -> NWEndpoint {
        // A URL, because the system WebSocket fails on an IP address given as host and port.
        .url(URL(string: "ws://127.0.0.1:\(try port(offset))/")!)
    }
}

/// A lock-protected value for collecting from callbacks.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T { lock.withLock { stored } }

    @discardableResult
    func update<R>(_ change: (inout T) -> R) -> R { lock.withLock { change(&stored) } }
}
