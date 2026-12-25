import Foundation

/// The address of a TCI server as a person types it: a host, which may carry a port and `ws://`.
public struct TCIAddress: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// `port` is used when the text names none, or one that is no port. Nil when it names no host.
    public init?(typed: String, port: UInt16) {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "ws://", options: [.anchored, .caseInsensitive]) {
            text = String(text[scheme.upperBound...].prefix { $0 != "/" }).trimmingCharacters(in: .whitespaces)
        }
        let host: Substring, rest: Substring
        if text.hasPrefix("[") {
            host = text.dropFirst().prefix { $0 != "]" }
            rest = text.dropFirst(host.count + 2)
        } else if text.filter({ $0 == ":" }).count > 1 {
            // An IPv6 address without brackets, whose last colon starts no port.
            host = text[...]
            rest = ""
        } else {
            host = text.prefix { $0 != ":" }
            rest = text.dropFirst(host.count)
        }
        guard !host.isEmpty else { return nil }
        self.host = String(host)
        self.port = Self.port(rest) ?? port
    }

    /// The port in ":40001".
    private static func port(_ text: Substring) -> UInt16? {
        let digits = text.dropFirst()
        // `UInt16` would also take a sign.
        guard text.hasPrefix(":"), digits.allSatisfy({ ("0"..."9").contains($0) }), let port = UInt16(digits), port > 0 else { return nil }
        return port
    }
}
