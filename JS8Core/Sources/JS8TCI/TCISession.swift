/// What a TCI server has said about itself, and what may be sent to it.
public struct TCISession: Sendable {
    public enum Event: Equatable, Sendable { case ready, frequency(UInt64), trx(Bool), mode(String) }

    public private(set) var isReady = false
    public private(set) var device = ""
    public private(set) var receiveOnly = false
    public private(set) var txEnabled = true
    /// Lower case.
    public private(set) var modes: [String] = []
    public private(set) var frequency: UInt64?
    /// Lower case.
    public private(set) var mode: String?
    public private(set) var trx = false
    /// 2 until the server echoes `audio_stream_channels`.
    public private(set) var audioChannels = 2
    /// The server's `audio_samplerate` echo.
    public private(set) var audioRate: Int?

    public var canTransmit: Bool { isReady && !receiveOnly && txEnabled }

    public init() {}

    /// Takes in one text message and says what happened, in order.
    public mutating func receive(_ text: String) -> [Event] {
        TCICommand.parse(text).compactMap { read($0) }
    }

    /// What to send once the server is ready, to start its audio in the form the app wants.
    public func setupCommands(setDataMode: Bool) -> [String] {
        var commands = ["audio_samplerate:12000;", "audio_stream_sample_type:int16;", "audio_stream_channels:1;"]
        if setDataMode, modes.contains("digu"), mode != "digu" {
            commands.append("modulation:0,digu;")
        }
        commands.append("audio_start:0;")
        return commands
    }

    public static func setFrequency(_ hz: UInt64) -> String { "vfo:0,0,\(hz);" }

    public static let readFrequency = "vfo:0,0;"

    public static func key(_ on: Bool) -> String { on ? "trx:0,true,tci;" : "trx:0,false;" }

    /// A command that is unknown, or lacks an argument it needs, changes nothing.
    private mutating func read(_ command: TCICommand) -> Event? {
        /// The argument at `index`, if it is there and not empty.
        func text(_ index: Int) -> String? {
            command.args.indices.contains(index) && !command.args[index].isEmpty ? command.args[index] : nil
        }
        let isReceiver0 = command.int(0) == 0

        switch command.name {
        case "ready":
            isReady = true
            return .ready
        case "device":
            if let name = text(0) { device = name }
        case "receive_only":
            if let value = command.bool(0) { receiveOnly = value }
        case "tx_enable":
            if isReceiver0, let value = command.bool(1) { txEnabled = value }
        case "modulations_list":
            let names = command.args.filter { !$0.isEmpty }.map { $0.lowercased() }
            if !names.isEmpty { modes = names }
        case "vfo":
            guard isReceiver0, command.int(1) == 0, let hz = command.uint64(2) else { break }
            frequency = hz
            return .frequency(hz)
        case "modulation":
            guard isReceiver0, let name = text(1)?.lowercased() else { break }
            mode = name
            return .mode(name)
        case "trx":
            guard isReceiver0, let on = command.bool(1) else { break }
            trx = on
            return .trx(on)
        case "audio_stream_channels":
            if let count = command.int(0), count > 0 { audioChannels = count }
        case "audio_samplerate":
            if let rate = command.int(0), rate > 0 { audioRate = rate }
        default:
            break
        }
        return nil
    }
}
