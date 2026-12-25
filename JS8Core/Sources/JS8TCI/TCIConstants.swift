/// The exact values of the TCI client. Times are in seconds.
public enum TCI {
    public static let defaultPort: UInt16 = 40001
    public static let serviceType = "_tci._tcp"
    public static let readyTimeout = 5.0, silenceTimeout = 3.0, txRequestTimeout = 1.0
    public static let readBackDelay = 1.2, keyLeadFloor = 0.4, handOverLead = 0.5
    public static let maxLostBlocks = 50, maxDrift = 0.25
    /// A sample rate from the server outside these is not used.
    public static let minSampleRate = 8000, maxSampleRate = 384_000
    public static let maxMessageBytes = 1 << 20
}

/// The TCI messages the user sees.
public enum TCIMessage {
    public static let nothingChosen = "Choose a TCI radio or type its address"
    public static func noAnswer(_ place: String) -> String { "No answer from a TCI server at \(place)" }
    public static let refused = "The TCI radio refused the connection. Another program may be using it, its radio may be off, or this device may not be on its network."
    public static let stoppedAnswering = "The TCI radio stopped answering. Reconnecting…"
    public static let cannotTransmit = "The TCI radio does not allow transmitting"
    public static let stoppedTransmission = "The TCI radio stopped the transmission"
    public static let noTransmitAudio = "The TCI radio did not take transmit audio"
    public static let notConnected = "The TCI radio is not connected"
    public static let cutShort = "A message was cut short because the TCI link was interrupted."
    public static let loopsStopped = "Heartbeat and CQ loops were stopped because the TCI link was interrupted."
}
