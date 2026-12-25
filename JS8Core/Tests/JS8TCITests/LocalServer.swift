import Foundation
import Network
import XCTest

/// A WebSocket server on this machine, for what the bench never does.
final class LocalServer: @unchecked Sendable {
    /// One client's connection, as the server sees it.
    struct Peer: @unchecked Sendable {
        let connection: NWConnection

        func send(_ data: Data, _ opcode: NWProtocolWebSocket.Opcode) {
            let context = NWConnection.ContentContext(identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
            connection.send(content: data, contentContext: context, completion: .idempotent)
        }

        func close() {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = .protocolCode(.normalClosure)
            connection.send(content: nil, contentContext: .init(identifier: "close", metadata: [metadata]), completion: .idempotent)
        }
    }

    let endpoint: NWEndpoint
    private let listener: NWListener
    private let peers = Box<[NWConnection]>([])

    /// `onBinary` gets the binary messages, `onText` everything else, and `onClose` runs when the
    /// client's close frame, or the end of the stream, comes in.
    init(onReady: @escaping @Sendable (Peer) -> Void = { _ in }, onText: @escaping @Sendable (String) -> Void = { _ in },
         onBinary: @escaping @Sendable (Data) -> Void = { _ in }, onClose: @escaping @Sendable () -> Void = {}) throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "js8.tests.tci.server")
        let up = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { up.signal() } }
        listener.newConnectionHandler = { [peers] connection in
            peers.update { $0.append(connection) }
            connection.stateUpdateHandler = { [weak connection] state in
                if case .ready = state, let connection { onReady(Peer(connection: connection)) }
            }
            Self.receive(connection, onText, onBinary, onClose)
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        guard up.wait(timeout: .now() + 5) == .success, let port = listener.port else { throw URLError(.cannotConnectToHost) }
        endpoint = .url(URL(string: "ws://127.0.0.1:\(port.rawValue)/")!)
    }

    deinit {
        listener.cancel()
        peers.value.forEach { $0.cancel() }
    }

    private static func receive(_ connection: NWConnection, _ onText: @escaping @Sendable (String) -> Void,
                                _ onBinary: @escaping @Sendable (Data) -> Void, _ onClose: @escaping @Sendable () -> Void) {
        connection.receiveMessage { [weak connection] data, context, _, error in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            // Once the client's close frame is in, the whole messages before it come with an error.
            guard let metadata, metadata.opcode != .close else { return onClose() }
            if let data {
                if metadata.opcode == .binary { onBinary(data) } else { onText(String(decoding: data, as: UTF8.self)) }
            }
            if let connection { receive(connection, onText, onBinary, onClose) }
        }
    }
}
