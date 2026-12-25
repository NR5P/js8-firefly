import Foundation

/// One TCI text command, such as `vfo:0,0,7078000;`.
public struct TCICommand: Equatable, Sendable {
    /// Lower case.
    public let name: String
    /// Each trimmed.
    public let args: [String]

    public init(_ name: String, _ args: [String] = []) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.args = args.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The commands in one text message, in order. Empty parts are skipped, and so is a final part
    /// with no `;`: a connection cut in mid-message hands over the piece as if it were whole.
    public static func parse(_ text: String) -> [TCICommand] {
        guard let end = text.lastIndex(of: ";") else { return [] }
        return text[..<end].split(separator: ";").compactMap { part in
            let part = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { return nil }
            let pieces = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let rest = pieces.count > 1 ? pieces[1] : ""
            let args = rest.isEmpty ? [] : rest.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            return TCICommand(String(pieces[0]), args)
        }
    }

    /// The command as it is sent.
    public var wire: String {
        args.isEmpty ? "\(name);" : "\(name):\(args.joined(separator: ","));"
    }

    public func int(_ index: Int) -> Int? {
        argument(index).flatMap { Int($0) }
    }

    public func uint64(_ index: Int) -> UInt64? {
        argument(index).flatMap { UInt64($0) }
    }

    public func bool(_ index: Int) -> Bool? {
        argument(index).flatMap { Bool($0.lowercased()) }
    }

    private func argument(_ index: Int) -> String? {
        args.indices.contains(index) ? args[index] : nil
    }
}
