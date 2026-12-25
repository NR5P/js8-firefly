import Foundation
import Network

/// One connection to a TCI server, as a radio: its frequency, its receive audio, and keying with
/// transmit audio handed over as the server asks for it.
///
/// Set the callbacks before `open()`. They all run on the link's own queue. It connects once:
/// after `.failed` the owner makes a new link to try again.
///
/// Everything may be called from any thread, also from inside a callback. What a call changes, the
/// getters show at once, and none but `close()` waits for anything. `close()` waits for a callback
/// that is running, so a callback must not wait for the thread that closes the link.
public final class TCILink: @unchecked Sendable {
    public enum Target: Equatable, Sendable {
        /// A Bonjour instance name of type `_tci._tcp` in `local.`
        case service(String)
        case host(String, UInt16)

        /// The name, or "host:port".
        public var place: String {
            switch self {
            case .service(let name): return name
            case .host(let host, let port): return "\(host):\(port)"
            }
        }

        public var endpoint: NWEndpoint {
            switch self {
            case .service(let name):
                return .service(name: name, type: TCI.serviceType, domain: "local.", interface: nil)
            case .host(let host, let port):
                // The system's WebSocket cannot connect to an IP address given as `.hostPort`.
                if let url = Self.url(host, port) { return .url(url) }
                return .hostPort(host: .init(host), port: .init(integerLiteral: port))
            }
        }

        private static func url(_ host: String, _ port: UInt16) -> URL? {
            guard !host.isEmpty else { return nil }
            var parts = URLComponents()
            parts.scheme = "ws"
            // Only an IPv6 address has colons. The `%` before its zone is encoded here too.
            parts.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            parts.port = Int(port)
            parts.path = "/"
            return parts.url
        }
    }

    public enum State: Equatable, Sendable { case connecting, connected, failed(String) }

    public struct Audio: Sendable {
        /// Mono, -1...1.
        public let samples: [Float]
        public let rate: Double
        /// UTC seconds of the first sample.
        public let time: Double
    }

    public var onState: (@Sendable (State) -> Void)?
    public var onFrequency: (@Sendable (UInt64) -> Void)?
    public var onTrx: (@Sendable (Bool) -> Void)?
    /// Lost blocks are already silence.
    public var onAudio: (@Sendable (Audio) -> Void)?
    /// Why a transmission ended that `key(false)` did not end, or did not begin: a `TCIMessage`.
    /// The link has already unkeyed the radio where it could.
    public var onTxCutShort: (@Sendable (String) -> Void)?

    private enum Phase { case idle, connecting, ready, failed, closed }

    private let target: Target
    private let setDataMode: Bool
    private let clock: @Sendable () -> Double
    private let level: @Sendable () -> Float
    private let queue = DispatchQueue(label: "js8.tci.link", qos: .userInitiated)
    private let isOnQueue = DispatchSpecificKey<Bool>()
    private let socket: TCIWebSocket

    // Used on the queue only.
    private var timer: DispatchSourceTimer?
    private var timeline = TCIRxTimeline()

    /// Guards everything below. Held only for a moment: never during a callback, `clock`, `level`,
    /// or the socket's `start` and `close`. Sending does not wait, so that is done under it, which
    /// keeps commands and transmit audio in the order of the changes they belong to.
    private let lock = NSLock()
    private var phase = Phase.idle
    private var session = TCISession()
    private var watch = TCIWatch()
    private var feed: TCITxFeed?
    private var keyed = false
    /// The `trx` commands of ours that the server has yet to echo, oldest first.
    private var echoesDue: [Bool] = []
    /// Receive audio from here on does not follow on from what came before.
    private var timelineIsStale = false
    private var rate = 48000.0
    private var txReplies: UInt32 = 0
    private var txFrames = 0
    private var readBack: DispatchWorkItem?

    /// `clock` gives UTC in seconds, and `level` the transmit level, 0...1.
    public init(target: Target, setDataMode: Bool,
                clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                level: @escaping @Sendable () -> Float = { 1 }) {
        self.target = target
        self.setDataMode = setDataMode
        self.clock = clock
        self.level = level
        socket = TCIWebSocket(endpoint: target.endpoint, queue: queue)
        queue.setSpecific(key: isOnQueue, value: true)
    }

    deinit {
        timer?.cancel()
        if keyed { socket.send(TCISession.key(false)) }
        queue.async { [socket] in socket.close() }
    }

    // MARK: Opening and closing

    /// Does nothing the second time, or after `close()`.
    public func open() {
        let isFirst = lock.withLock {
            guard phase == .idle else { return false }
            phase = .connecting
            watch.opened(now: Self.uptime)
            return true
        }
        guard isFirst else { return }
        queue.async { [self] in
            socket.onMessage = { [weak self] in self?.received($0) }
            socket.onEnd = { [weak self] in self?.ended($0) }
            call { onState?(.connecting) }
            guard lock.withLock({ phase == .connecting }) else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.check() }
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
            timer.resume()
            self.timer = timer
            socket.start()
        }
    }

    /// Unkeys the radio first when it is keyed. Once this has returned no callback is called.
    public func close() {
        lock.withLock {
            guard phase != .closed else { return }
            unkey()
            phase = .closed
            readBack?.cancel()
        }
        if DispatchQueue.getSpecific(key: isOnQueue) == true {
            disconnect()
        } else {
            queue.sync { disconnect() }
        }
    }

    /// On the queue.
    private func disconnect() {
        timer?.cancel()
        timer = nil
        socket.close()
    }

    /// On the queue. Ends the link for good.
    private func fail(_ message: String) {
        let wasKeyed: Bool? = lock.withLock {
            guard phase == .connecting || phase == .ready else { return nil }
            let wasKeyed = unkey()
            phase = .failed
            readBack?.cancel()
            return wasKeyed
        }
        guard let wasKeyed else { return }
        disconnect()
        if wasKeyed { call { onTxCutShort?(TCIMessage.stoppedAnswering) } }
        call { onState?(.failed(message)) }
    }

    /// On the queue. Every callback goes through here, so that none is called after `close()`.
    private func call(_ callback: () -> Void) {
        guard lock.withLock({ phase != .closed }) else { return }
        callback()
    }

    // MARK: Control

    /// Does nothing while not connected. What the radio made of it comes by `onFrequency`.
    public func setFrequency(_ hz: UInt64) {
        lock.withLock {
            guard phase == .ready else { return }
            socket.send(TCISession.setFrequency(hz))
            readBack?.cancel()
            let read = DispatchWorkItem { [weak self] in self?.readFrequency() }
            readBack = read
            queue.asyncAfter(deadline: .now() + TCI.readBackDelay, execute: read)
        }
    }

    private func readFrequency() {
        lock.withLock {
            guard phase == .ready else { return }
            socket.send(TCISession.readFrequency)
        }
    }

    /// Call when `clock` has been set forward or back: the next block of receive audio is placed by
    /// the clock again, and not at the end of the one before.
    public func restartReceiveTimeline() {
        lock.withLock { timelineIsStale = true }
    }

    /// Sets what the next requests for transmit audio are answered from; silence when nil. A request
    /// at another rate than the feed's ends the transmission.
    public func prepare(_ feed: TCITxFeed?) {
        lock.withLock { self.feed = feed }
    }

    /// Keying where it is not allowed sends nothing and gives `onTxCutShort`. Unkeying is sent
    /// whenever the link is connected, also when it does not count itself keyed: the radio may be
    /// transmitting all the same.
    public func key(_ on: Bool) {
        lock.withLock {
            guard on else {
                if !unkey(), phase == .ready { sendKey(false) }
                return
            }
            guard phase == .ready, session.canTransmit else {
                return queue.async { [self] in call { onTxCutShort?(TCIMessage.cannotTransmit) } }
            }
            sendKey(true)
            keyed = true
            watch.keyed(now: Self.uptime)
            txReplies = 0
            txFrames = 0
        }
    }

    /// Under the lock. The way out of every transmission, whoever ended it, so that the link never
    /// stops counting itself keyed without telling the server. False when not keyed.
    @discardableResult
    private func unkey() -> Bool {
        guard keyed else { return false }
        sendKey(false)
        keyed = false
        watch.unkeyed(now: Self.uptime)
        timelineIsStale = true
        return true
    }

    /// Under the lock.
    private func sendKey(_ on: Bool) {
        socket.send(TCISession.key(on))
        echoesDue.append(on)
    }

    // MARK: State

    public var canTransmit: Bool { lock.withLock { phase == .ready && session.canTransmit } }

    /// 48000 until the server names another rate or sends audio at one; always within
    /// `TCI.minSampleRate...TCI.maxSampleRate`, as `Audio.rate` is.
    public var streamRate: Double { lock.withLock { rate } }

    public var isKeyed: Bool { lock.withLock { keyed } }

    /// A feed is set, and it has not been handed over and played to its end.
    public func isFeeding(now: Double) -> Bool {
        lock.withLock {
            guard let feed else { return false }
            return !(feed.isFinished && now >= feed.end)
        }
    }

    /// Mono frames handed to the server since the last `key(true)`.
    public var txFramesSent: Int { lock.withLock { txFrames } }

    // MARK: From the server, on the queue

    private func received(_ message: TCIWebSocket.Message) {
        lock.withLock { watch.heard(now: Self.uptime) }
        switch message {
        case .text(let text):
            received(text)
        case .binary(let data):
            guard let frame = try? TCIFrame.decode(data) else { return }
            switch frame.header.type {
            case .txChrono: answer(frame.header)
            case .rxAudio: if frame.header.receiver == 0 { play(frame) }
            case .iq, .txAudio, .lineOut: break
            }
        }
    }

    private func received(_ text: String) {
        let events = lock.withLock {
            let before = session.audioRate
            let events = session.receive(text)
            if let named = session.audioRate, named != before, Self.isUsable(rate: named) { rate = Double(named) }
            return events
        }
        for event in events {
            switch event {
            case .ready:
                if becameReady() { call { onState?(.connected) } }
            case .frequency(let hz):
                call { onFrequency?(hz) }
            case .trx(let on):
                let wasStopped = serverSaid(trx: on)
                call { onTrx?(on) }
                if wasStopped { call { onTxCutShort?(TCIMessage.stoppedTransmission) } }
            case .mode:
                break
            }
        }
    }

    /// False when it was ready before.
    private func becameReady() -> Bool {
        lock.withLock {
            guard phase == .connecting else { return false }
            phase = .ready
            watch.ready(now: Self.uptime)
            session.setupCommands(setDataMode: setDataMode).forEach { socket.send($0) }
            return true
        }
    }

    /// Whether a `trx` from the server ended a transmission of ours, which is then unkeyed from
    /// here too: the server may have said it before it read our keying.
    ///
    /// The server answers in order, so an echo also settles what was sent before the command it
    /// answers. If a stop of the server's own passes for an echo, the missing requests for audio
    /// end the transmission instead.
    private func serverSaid(trx on: Bool) -> Bool {
        lock.withLock {
            if let echoed = echoesDue.firstIndex(of: on) {
                echoesDue.removeSubrange(...echoed)
                return false
            }
            return !on && unkey()
        }
    }

    private func play(_ frame: TCIFrame) {
        let samples = frame.channel0(fallbackChannels: lock.withLock { session.audioChannels })
        guard Self.isUsable(rate: Int(frame.header.sampleRate)), !samples.isEmpty else { return }
        let rate = Double(frame.header.sampleRate)
        let isWanted = lock.withLock {
            self.rate = rate
            if keyed || timelineIsStale { timeline.reset() }
            timelineIsStale = false
            return !keyed
        }
        guard isWanted else { return }
        // Read after `timelineIsStale`: whoever set the clock did so before setting that.
        let arrival = clock()

        var place = timeline.place(count: frame.header.count, frames: samples.count, rate: rate, arrival: arrival)
        if place.silenceFrames > TCI.maxMessageBytes {
            // Only huge blocks get here. Start again rather than fill memory with silence.
            timeline.reset()
            place = timeline.place(count: frame.header.count, frames: samples.count, rate: rate, arrival: arrival)
        }
        let silence = [Float](repeating: 0, count: place.silenceFrames)
        call { onAudio?(Audio(samples: silence + samples, rate: rate, time: place.time)) }
    }

    /// Hands over the transmit audio the server asks for. A request at a rate that is not usable
    /// counts as none.
    private func answer(_ chrono: TCIFrameHeader) {
        guard Self.isUsable(rate: Int(chrono.sampleRate)) else { return }
        let now = clock(), level = level()
        let isWrongRate = lock.withLock {
            guard keyed else { return false }
            if let feed, feed.rate != Double(chrono.sampleRate) {
                // The feed would go on the air at the wrong speed.
                unkey()
                return true
            }
            watch.txRequest(now: Self.uptime)
            let asked = Self.txFrames(asked: chrono, fallbackChannels: session.audioChannels)
            // The feed may give fewer than asked.
            let mono = feed?.next(asked, now: now, level: level) ?? [Float](repeating: 0, count: asked)
            socket.send(Self.txFrame(answering: chrono, mono: mono, fallbackChannels: session.audioChannels, count: txReplies))
            txReplies &+= 1
            txFrames += mono.count
            return false
        }
        if isWrongRate { call { onTxCutShort?(TCIMessage.noTransmitAudio) } }
    }

    private static func isUsable(rate: Int) -> Bool { (TCI.minSampleRate...TCI.maxSampleRate).contains(rate) }

    private func ended(_ how: TCIWebSocket.End) {
        if case .refused(_, let line) = how {
            fail(line ?? TCIMessage.refused)
        } else {
            let wasReady = lock.withLock { phase == .ready }
            fail(wasReady ? TCIMessage.stoppedAnswering : TCIMessage.noAnswer(target.place))
        }
    }

    // MARK: The watch, on the queue

    private func check() {
        let verdict = lock.withLock {
            let verdict = watch.check(now: Self.uptime)
            if verdict == .noTxRequest { unkey() }
            return verdict
        }
        switch verdict {
        case .ok: break
        case .noReady: fail(TCIMessage.noAnswer(target.place))
        case .silent: fail(TCIMessage.stoppedAnswering)
        case .noTxRequest: call { onTxCutShort?(TCIMessage.noTransmitAudio) }
        }
    }

    /// Seconds for the watch: unlike `clock`, never set forward or back.
    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Transmit frames

    /// The reply to a request for transmit audio: `mono` in every channel, in the format asked.
    static func txFrame(answering chrono: TCIFrameHeader, mono: [Float], fallbackChannels: Int, count: UInt32) -> Data {
        let channels = channels(of: chrono, fallback: fallbackChannels)
        let samples = channels == 1 ? mono : mono.flatMap { repeatElement($0, count: channels) }
        return TCIFrame.encode(type: .txAudio, samples: samples, format: chrono.format, rate: chrono.sampleRate,
                               channels: UInt32(clamping: channels), receiver: chrono.receiver, count: count)
    }

    /// How many mono frames to answer a request with: what it asks for, but at most one second and
    /// at most what fits in one message.
    static func txFrames(asked chrono: TCIFrameHeader, fallbackChannels: Int) -> Int {
        let channels = channels(of: chrono, fallback: fallbackChannels)
        // Divided one after the other: the product of the two divisors could overflow.
        let room = (TCI.maxMessageBytes - TCIFrameHeader.size) / chrono.format.bytesPerSample / channels
        return min(Int(chrono.length) / channels, Int(chrono.sampleRate), room)
    }

    private static func channels(of header: TCIFrameHeader, fallback: Int) -> Int {
        header.channels > 0 ? Int(header.channels) : max(1, fallback)
    }
}
