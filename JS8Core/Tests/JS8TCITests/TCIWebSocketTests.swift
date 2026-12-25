import Foundation
import Network
import XCTest
@testable import JS8TCI

final class TCIWebSocketTests: XCTestCase {
    private let queue = DispatchQueue(label: "js8.tests.tci.websocket")

    // MARK: Against the bench

    func testOpensAndHearsTheGreeting() throws {
        let c = Client(try Bench.endpoint(), queue)
        c.socket.start()
        wait(for: [c.opened, c.heard(.text("ready;"))], timeout: 5)
        XCTAssertEqual(c.messages.value.first, .text("protocol:Link705,2.1;"))
        c.closeAndExpectSilence(self)
    }

    func testSendsTextAndGetsTheEcho() throws {
        let c = Client(try Bench.endpoint(), queue)
        c.socket.start()
        wait(for: [c.heard(.text("ready;"))], timeout: 5)
        let there = c.heard(.text("vfo:0,0,7078000;"))
        c.socket.send("vfo:0,0,7078000;")
        wait(for: [there], timeout: 5)
        // Leave the bench as found.
        let back = c.heard(.text("vfo:0,0,7074000;"), afresh: true)
        c.socket.send("vfo:0,0,7074000;")
        wait(for: [back], timeout: 5)
        c.closeAndExpectSilence(self)
    }

    func testBinaryFramesArrive() throws {
        let c = Client(try Bench.endpoint(), queue)
        c.socket.start()
        wait(for: [c.heard(.text("ready;"))], timeout: 5)
        let frame = c.heard("a binary message") { if case .binary(let d) = $0 { return d.count >= 64 } else { return false } }
        c.socket.send("audio_start:0;")
        wait(for: [frame], timeout: 5)
        c.closeAndExpectSilence(self)
    }

    func testARefusalIsReported() throws {
        for offset: UInt16 in [1, 2] {      // 503, then 403
            let c = Client(try Bench.endpoint(offset), queue)
            c.socket.start()
            wait(for: [c.ended], timeout: 5)
            XCTAssertEqual(c.ends.value, [.refused(status: nil, line: nil)])
            XCTAssertEqual(c.opens.value, 0)
        }
    }

    // MARK: Without the bench

    func testNothingListening() {
        let c = Client(.url(URL(string: "ws://127.0.0.1:9/")!), queue)
        c.socket.start()
        wait(for: [c.ended], timeout: 5)
        guard case .failed = c.ends.value.first else { return XCTFail("\(c.ends.value)") }
        XCTAssertEqual(c.opens.value, 0)
    }

    func testAServerThatClosesEndsItOnce() throws {
        let server = try LocalServer { server in server.close() }
        let c = Client(server.endpoint, queue)
        c.socket.start()
        wait(for: [c.ended], timeout: 5)
        settle()
        XCTAssertEqual(c.ends.value, [.closed])
        XCTAssertEqual(c.opens.value, 1)
        // All of these come too late and do nothing.
        c.socket.send("late;"); c.socket.send(Data([1])); c.socket.close(); c.socket.close(); c.socket.start()
        settle()
        XCTAssertEqual(c.ends.value, [.closed])
        XCTAssertEqual(c.opens.value, 1)
    }

    func testWhatCameBeforeTheCloseIsStillDelivered() throws {
        let texts = (0..<50).map { "m\($0);" }
        let server = try LocalServer { server in
            texts.forEach { server.send(Data($0.utf8), .text) }
            server.close()
        }
        let c = Client(server.endpoint, queue)
        c.socket.start()
        wait(for: [c.ended], timeout: 5)
        XCTAssertEqual(c.messages.value, texts.map { .text($0) })
        XCTAssertEqual(c.ends.value, [.closed])
    }

    func testAMessageAtTheLimitArrives() throws {
        let server = try LocalServer { $0.send(Data(count: TCI.maxMessageBytes), .binary) }
        let c = Client(server.endpoint, queue)
        c.socket.start()
        wait(for: [c.heard(.binary(Data(count: TCI.maxMessageBytes)))], timeout: 5)
        c.closeAndExpectSilence(self)
    }

    func testAMessageOverTheLimitEndsIt() throws {
        try expectFailure { $0.send(Data(count: TCI.maxMessageBytes + 1), .binary) }
    }

    /// The system's WebSocket ends the connection for this, as RFC 6455 asks,
    /// so the text cannot just be dropped. It is never handed over.
    func testTextThatIsNotUTF8IsNeverHandedOver() throws {
        try expectFailure { $0.send(Data([0xFF, 0xFE, 0x41]), .text) }
    }

    private func expectFailure(_ onReady: @escaping @Sendable (LocalServer.Peer) -> Void) throws {
        let server = try LocalServer(onReady: onReady)
        let c = Client(server.endpoint, queue)
        c.socket.start()
        wait(for: [c.ended], timeout: 5)
        settle()
        XCTAssertEqual(c.ends.value.count, 1)
        guard case .failed = c.ends.value.first else { return XCTFail("\(c.ends.value)") }
        XCTAssertEqual(c.messages.value, [])
    }

    /// Also when the owner lets go of the socket at once, and nothing sent
    /// after `close()` goes out.
    func testWhatIsSentJustBeforeCloseStillArrives() throws {
        let heard = Box<[String]>([])
        let arrived = expectation(description: "the server hears it")
        let server = try LocalServer(onText: { text in
            heard.update { $0.append(text) }
            if text == "trx:0,false;" { arrived.fulfill() }
        })
        var c: Client? = Client(server.endpoint, queue)
        c?.socket.start()
        wait(for: [c!.opened], timeout: 5)
        c?.socket.send("trx:0,false;")
        c?.socket.close()
        c?.socket.send("trx:0,true;")
        c = nil
        wait(for: [arrived], timeout: 5)
        settle()
        XCTAssertEqual(heard.value.filter { !$0.isEmpty }, ["trx:0,false;"])
    }

    func testCallsBeforeStartDoNotTrap() throws {
        let server = try LocalServer()
        let c = Client(server.endpoint, queue)
        c.socket.send("early;"); c.socket.send(Data([1]))
        c.socket.close(); c.socket.close()
        c.socket.start()
        settle()
        XCTAssertEqual(c.opens.value, 0)
        XCTAssertEqual(c.ends.value, [])
    }

    func testClosingInsideACallbackIsTheLastWord() throws {
        let server = try LocalServer { server in
            for _ in 0..<20 { server.send(Data("a;".utf8), .text) }
            server.close()
        }
        let messages = Box(0), ends = Box(0)
        let first = expectation(description: "a message")
        let socket = TCIWebSocket(endpoint: server.endpoint, queue: queue)
        socket.onMessage = { [unowned socket] _ in
            socket.close()
            if messages.update({ $0 += 1; return $0 }) == 1 { first.fulfill() }
        }
        socket.onEnd = { _ in ends.update { $0 += 1 } }
        socket.start()
        wait(for: [first], timeout: 5)
        settle()
        XCTAssertEqual(messages.value, 1)
        XCTAssertEqual(ends.value, 0)
    }

    /// The server closes while another thread calls `close()`: once that call
    /// has returned nothing more may be called, whichever came first.
    func testNothingIsCalledOnceCloseHasReturned() throws {
        let server = try LocalServer { server in
            for _ in 0..<5 { server.send(Data("a;".utf8), .text) }
            server.close()
        }
        for round in 0..<100 {
            let closed = Box(false), late = Box(0), ends = Box(0)
            let opened = DispatchSemaphore(value: 0)
            let socket = TCIWebSocket(endpoint: server.endpoint, queue: queue)
            socket.onOpen = { opened.signal() }
            socket.onMessage = { _ in if closed.value { late.update { $0 += 1 } } }
            socket.onEnd = { _ in
                if closed.value { late.update { $0 += 1 } }
                ends.update { $0 += 1 }
            }
            socket.start()
            XCTAssertEqual(opened.wait(timeout: .now() + 5), .success)
            usleep(UInt32(round * 10))
            socket.close()
            closed.update { $0 = true }
            queue.sync {}
            usleep(2000)
            queue.sync {}
            XCTAssertEqual(late.value, 0)
            XCTAssertLessThanOrEqual(ends.value, 1)
        }
    }

    /// Time for a callback that should not come to come.
    private func settle() { Thread.sleep(forTimeInterval: 0.3) }
}

/// A `TCIWebSocket` with everything it calls back collected.
private final class Client: @unchecked Sendable {
    let socket: TCIWebSocket
    let opens = Box(0)
    let messages = Box<[TCIWebSocket.Message]>([])
    let ends = Box<[TCIWebSocket.End]>([])
    let opened = XCTestExpectation(description: "onOpen")
    let ended = XCTestExpectation(description: "onEnd")
    private let waiting = Box<[(@Sendable (TCIWebSocket.Message) -> Bool, XCTestExpectation)]>([])

    init(_ endpoint: NWEndpoint, _ queue: DispatchQueue) {
        socket = TCIWebSocket(endpoint: endpoint, queue: queue)
        socket.onOpen = { [opens, opened] in
            dispatchPrecondition(condition: .onQueue(queue))
            opens.update { $0 += 1 }
            opened.fulfill()
        }
        socket.onMessage = { [messages, waiting] message in
            dispatchPrecondition(condition: .onQueue(queue))
            messages.update { $0.append(message) }
            waiting.update { list in
                list.removeAll { matches, found in
                    guard matches(message) else { return false }
                    found.fulfill()
                    return true
                }
            }
        }
        socket.onEnd = { [ends, ended] end in
            dispatchPrecondition(condition: .onQueue(queue))
            ends.update { $0.append(end) }
            ended.fulfill()
        }
    }

    /// Fulfilled when the message arrives, or at once when it already has,
    /// unless `afresh`.
    func heard(_ message: TCIWebSocket.Message, afresh: Bool = false) -> XCTestExpectation {
        heard("\(message)", afresh: afresh) { $0 == message }
    }

    func heard(_ what: String, afresh: Bool = false,
               _ matches: @escaping @Sendable (TCIWebSocket.Message) -> Bool) -> XCTestExpectation {
        let found = XCTestExpectation(description: what)
        waiting.update { list in
            if !afresh, messages.value.contains(where: matches) { found.fulfill() } else { list.append((matches, found)) }
        }
        return found
    }

    func closeAndExpectSilence(_ test: XCTestCase) {
        socket.close()
        let count = messages.value.count
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(ends.value, [])
        XCTAssertEqual(messages.value.count, count)
        XCTAssertEqual(opens.value, 1)
    }
}
