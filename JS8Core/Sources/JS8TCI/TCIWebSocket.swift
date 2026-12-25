import Foundation
import Network

/// One WebSocket connection to a TCI server, on the system's WebSocket.
///
/// Set the callbacks before `start()`. All three run on `queue`. It connects
/// once: the owner makes a new one to try again. A server that never answers
/// gives no callback at all, so the owner needs a timeout of its own.
///
/// `send` and `close` may be called from any thread and at any time.
///
/// The system's WebSocket ends the connection by itself, with `.failed`, for a
/// message over `TCI.maxMessageBytes` and for text that is not UTF-8.
public final class TCIWebSocket: @unchecked Sendable {
    public enum Message: Equatable, Sendable { case text(String), binary(Data) }

    public enum End: Equatable, Sendable {
        /// By either side, properly.
        case closed
        /// An HTTP answer in place of the upgrade. The system's WebSocket shows
        /// neither the status nor the text, so both are nil.
        case refused(status: Int?, line: String?)
        /// Anything else, described.
        case failed(String)
    }

    public var onOpen: (@Sendable () -> Void)?
    public var onMessage: (@Sendable (Message) -> Void)?
    /// Exactly once, and never after `close()` from our side.
    public var onEnd: (@Sendable (End) -> Void)?

    private enum Phase { case idle, connecting, open, over }

    private let connection: NWConnection
    private let queue: DispatchQueue
    /// Guards `phase`, and is held while a callback runs, so that nothing is
    /// called once `close()` has returned. Recursive, so that a callback may
    /// itself call `close()`.
    private let lock = NSRecursiveLock()
    private var phase = Phase.idle
    /// Guards `sendsNoMore`. Apart from `lock`, so that `send` never waits for a
    /// callback, and never held while anything is called back.
    private let sendLock = NSLock()
    private var sendsNoMore = false

    /// An IP address must come as a `.url` endpoint (`ws://address:port/`): the
    /// system's WebSocket fails at once when given one as `.hostPort`.
    public init(endpoint: NWEndpoint, queue: DispatchQueue) {
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = TCI.maxMessageBytes
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        connection = NWConnection(to: endpoint, using: parameters)
        self.queue = queue
    }

    deinit {
        // After `close()` the connection cancels itself once all is sent.
        if phase != .over { connection.cancel() }
    }

    /// Does nothing the second time, or after `close()`.
    public func start() {
        lock.withLock {
            guard phase == .idle else { return }
            phase = .connecting
            connection.stateUpdateHandler = { [weak self] in self?.stateChanged($0) }
            connection.start(queue: queue)
        }
    }

    public func send(_ text: String) { send(Data(text.utf8), as: .text) }
    public func send(_ data: Data) { send(data, as: .binary) }

    /// What was sent on an open connection before this still goes out; what is
    /// sent after it does not. Called from another thread than the queue's, it
    /// waits for a callback that is running, so do not hold a lock that a
    /// callback takes.
    public func close() {
        lock.withLock {
            let wasOpen = phase == .open
            guard phase != .over else { return }
            phase = .over
            sendLock.withLock {
                sendsNoMore = true
                guard wasOpen else { return connection.cancel() }
                // Cancelling at once would drop what is still on its way out,
                // so that waits until the close frame behind it has gone.
                let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
                metadata.closeCode = .protocolCode(.normalClosure)
                connection.send(content: nil, contentContext: .init(identifier: "close", metadata: [metadata]),
                                completion: .contentProcessed { [connection] _ in connection.cancel() })
            }
        }
    }

    private func send(_ content: Data, as opcode: NWProtocolWebSocket.Opcode) {
        let context = NWConnection.ContentContext(identifier: "tci", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        sendLock.withLock {
            guard !sendsNoMore else { return }
            // A send that fails shows up as the connection's end.
            connection.send(content: content, contentContext: context, completion: .idempotent)
        }
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lock.withLock {
                guard phase == .connecting else { return }
                phase = .open
                onOpen?()
                receive()
            }
        case .waiting(let error):
            // The system would wait for the network to change. The owner tries
            // again by itself instead.
            end(error)
        case .failed(let error):
            // An open connection has a receive waiting. That one hands over what
            // came before the failure, then the close frame or the error, and so
            // ends it.
            lock.withLock { if phase != .open { end(error) } }
        default:
            break
        }
    }

    /// While the phase is open there is always one receive waiting.
    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            self?.received(data, context, error)
        }
    }

    private func received(_ data: Data?, _ context: NWConnection.ContentContext?, _ error: NWError?) {
        let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        lock.withLock {
            guard phase == .open else { return }
            if metadata?.opcode == .close { return end(.closed) }
            // Once the server's close frame is in, the messages before it come
            // with "not connected" and are whole. With any other error what came
            // may be a piece of a message.
            if let error, metadata == nil || error != .posix(.ENOTCONN) { return end(error) }
            switch metadata?.opcode {
            case .text: if let text = String(data: data ?? Data(), encoding: .utf8) { onMessage?(.text(text)) }
            case .binary: onMessage?(.binary(data ?? Data()))
            case nil: return end(.closed)       // the stream ended without a close frame
            default: break                      // ping, which the system answers, and pong
            }
            if phase == .open { receive() }
        }
    }

    private func end(_ error: NWError) {
        lock.withLock {
            // Before the connection is ready this means that something answered
            // and did not upgrade.
            if phase == .connecting, error == .posix(.ECONNABORTED) {
                end(.refused(status: nil, line: nil))
            } else {
                end(.failed(error.localizedDescription))
            }
        }
    }

    private func end(_ how: End) {
        lock.withLock {
            guard phase == .connecting || phase == .open else { return }
            phase = .over
            connection.cancel()
            onEnd?(how)
        }
    }
}
