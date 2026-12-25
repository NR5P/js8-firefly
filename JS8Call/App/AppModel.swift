import AVFoundation
import CoreGraphics
import Foundation
import JS8Core
import JS8TCI
import Combine
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Marker drawn on the waterfall for each decode.
struct DecodeMarker: Identifiable, Hashable {
    let id = UUID()
    let frequency: Float
    let bandwidth: Int
    let label: String
    let date: Date
    let submode: JS8Submode
}

/// Waterfall, spectrum, decode labels and input level: updated up to 20 times a second.
@MainActor
final class LiveFeed: ObservableObject {
    @Published var waterfallImage: CGImage?
    @Published var spectrum: [Float] = []
    @Published var periodMarks: [WaterfallRenderer.PeriodMark] = []
    @Published var markers: [DecodeMarker] = []
    @Published var inputLevel: Float = -120
    /// When the input last came within 0.5 dB of full scale.
    @Published var lastClip = Date.distantPast
}

/// Central coordinator: audio, decoding, transmit timing, PTT, rig control
/// and the JS8 station engine.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet { settingsChanged(from: oldValue) }
    }

    let station: JS8Station
    let audio = AudioIO()
    let rig = RigController()
    let locator = GridLocator()
    private let waterfall = WaterfallRenderer()
    /// Values that change many times a second, kept apart so only the waterfall and meters redraw for them.
    let live = LiveFeed()
    private var forwarders: [AnyCancellable] = []

    // UI snapshots
    @Published private(set) var bandRows: [BandActivityRow] = []
    @Published private(set) var calls: [CallDetail] = []
    @Published private(set) var conversation: [ConversationLine] = []
    @Published private(set) var bandConversation: [ConversationLine] = []
    @Published private(set) var inbox: [InboxMessage] = []
    @Published private(set) var pendingReplies: [PendingReply] = []
    /// Hardware RX gain, or nil when the audio interface doesn't expose one.
    @Published private(set) var inputGain: Float?
    @Published private(set) var isTransmitting = false
    @Published private(set) var isTuning = false
    @Published private(set) var txText = ""
    @Published private(set) var queuedFrames = 0
    @Published private(set) var heartbeatLoop = false
    @Published private(set) var cqLoop = false
    @Published private(set) var averageDT: Float = 0
    @Published private(set) var decodeCount = 0
    @Published private(set) var lastDecodeInfo = ""
    @Published private(set) var lastError: String?
    /// The error on screen came from the audio engine, so it clears once input runs again.
    private var lastErrorIsAudio = false
    private static let microphoneMessage = "Microphone access is needed to receive. Enable it in Settings."
    /// That the TCI link is down or being tried again. Clears by itself once it is connected.
    @Published private(set) var tciLinkError: String?
    /// That a break of the TCI link switched the loops off. Stays until dismissed.
    @Published private(set) var tciLoopsNotice: String?
    /// The TCI messages about a transmission; every other one says how the link is.
    private static let tciTransmitMessages = [TCIMessage.cannotTransmit, TCIMessage.stoppedTransmission, TCIMessage.noTransmitAudio,
                                              TCIMessage.cutShort]
    @Published private(set) var routeDescription = ""
    @Published private(set) var usbConnected = false
    @Published private(set) var audioRunning = false
    @Published var banner: String?

    var selectedCallsign: String {
        get { station.selectedCallsign }
        set {
            station.selectedCallsign = newValue.uppercased()
            refresh()
        }
    }

    /// Outgoing message box. Non-empty text pauses auto-replies, as in JS8Call.
    @Published var draft: String = "" {
        didSet { if station.draftText != draft { station.draftText = draft } }
    }

    private var decoders: [JS8Submode: JS8ModeDecoder] = [:]
    private let decodeQueue = DispatchQueue(label: "js8.decode", qos: .userInitiated)
    private var lastDecodedPeriod: [JS8Submode: Double] = [:]
    private var decodesInFlight = 0
    private var recentDT: [Float] = []
    private var timers: [Timer] = []
    private var catPTTOn = false
    private var lastRefresh = Date.distantPast
    private var started = false
    /// Band chat lines already checked against the watch list, and when each term last notified.
    private var watchSeenLines: Set<UUID> = []
    private var watchLastAlert: [String: Date] = [:]
    private var lastAudioRestart = Date.distantPast
    #if DEBUG
    private var demo: DemoAir?
    #endif

    /// True when scripted demo stations stand in for the radio (screenshots).
    private var isDemo: Bool {
        #if DEBUG
        return demo != nil
        #else
        return false
        #endif
    }

    /// The radio is worked over TCI, which carries the audio too. Demo stations work no radio.
    private var usesTCI: Bool { settings.rig.connection == .tci && !isDemo }

    init() {
        var s = AppSettings.load()
        // Every launch starts on Normal, the speed most stations are listening on.
        s.submode = .normal
        #if DEBUG
        if DemoAir.isEnabled { DemoAir.configure(&s) }
        #endif
        settings = s
        AppClock.offset = s.clockOffset
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JS8Call", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var inboxURL: URL? = support.appendingPathComponent("inbox.json")
        #if DEBUG
        // Each demo run starts with an empty inbox.
        if DemoAir.isEnabled { inboxURL = nil }
        #endif
        station = JS8Station(config: s.station, inbox: Inbox(url: inboxURL),
                             clock: { AppClock.now() })
        applyStationSettings()
        station.onNotify = { [weak self] kind, text in self?.notify(kind, text) }
        station.inbox.onChange = { [weak self] in
            DispatchQueue.main.async { self?.inbox = self?.station.inbox.messages.reversed() ?? [] }
        }
        inbox = station.inbox.messages.reversed()
        rig.onFrequency = { [weak self] hz in
            guard let self else { return }
            if self.settings.dialFrequency != hz { self.settings.dialFrequency = hz }
        }
        rig.onTCIBreak = { [weak self] in self?.tciBreak($0) }
        rig.onTCIChange = { [weak self] in
            guard let self else { return }
            self.applyTCIGate()
            if self.rig.isConnected { self.tciLinkError = nil }
            // Closed by hand (Reconnect, another radio) with something under way: that is a break too. So
            // it is with a loop on, which would key by itself whenever a connection comes up again.
            if !self.rig.isConnected,
               self.isTuning || self.station.isMessageQueuedForTransmit || self.usesTCI && self.isLooping { self.tciBreak(nil) }
        }
        waterfall.rangeDB = s.waterfallRangeDB
        waterfall.brightness = s.waterfallBrightness
        // Views read rig and locator state through the model, so pass their changes on.
        forwarders = [rig.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
                      locator.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }]
        locator.onGrid = { [weak self] grid in
            guard let self, self.settings.station.grid != grid else { return }
            self.settings.station.grid = grid
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        #if DEBUG
        if DemoAir.isEnabled {
            audio.spectrum.onRow = { [weak self] row in self?.waterfall.add(row: row) }
            demo = DemoAir(ring: audio.ring, spectrum: audio.spectrum) { [weak self] level in self?.live.inputLevel = level }
            demo?.start()
            requestNotificationPermission()
            audioRunning = true
            startTimers()
            return
        }
        #endif
        audio.onError = { [weak self] msg in
            DispatchQueue.main.async {
                self?.lastError = msg
                self?.lastErrorIsAudio = true
            }
        }
        audio.onInputLevel = { [weak self] l, peak in
            DispatchQueue.main.async {
                self?.live.inputLevel = l
                if peak >= 0.944 { self?.live.lastClip = Date() }
            }
        }
        audio.outputLevel = settings.tx.outputLevel
        audio.preferredInputGain = settings.inputGain
        audio.spectrum.onRow = { [weak self] row in self?.waterfall.add(row: row) }
        audio.inputChannel = settings.inputChannel
        #if os(macOS)
        applyMacDevices()
        #endif

        // Before `rig.configure`: a TCI link takes these as it is made.
        rig.tciClock = { AppClock.nowSeconds() }
        rig.tciLevel = { [audio] in audio.outputLevel }
        rig.onTCIAudio = { [audio] a in audio.writeExternal(a.samples, rate: a.rate, time: a.time) }
        applyAudioSource()

        #if os(iOS)
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                    self.restartAudio()
                    if !self.usesTCI {
                        self.banner = self.audio.isUSBInterfaceConnected ? "USB audio interface connected" : "Audio route changed"
                    }
                    self.adaptPTTToInterface()
                }
                self.routeDescription = self.audio.routeDescription
                self.usbConnected = self.audio.isUSBInterfaceConnected
                self.inputGain = self.audio.inputGain
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated {
                if type == .ended { self?.restartAudio() }
            }
        }
        // The media server crashed and was relaunched: every audio object is invalid.
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAudio() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.audio.isStalled else { return }
                self.restartAudio()
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.usesTCI else { return }
                // The unkeying and the closing go out after this returns, so iOS must not freeze the app at once.
                let sending = UIApplication.shared.beginBackgroundTask()
                self.tciBreak(nil)
                self.rig.tciSuspend()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { UIApplication.shared.endBackgroundTask(sending) }
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rig.tciResume() }
        }
        #endif
        #if os(macOS)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Unkeys the radio while the connection still exists.
                guard let self, self.usesTCI else { return }
                self.tciBreak(nil)
            }
        }
        #endif
        audio.onConfigurationChange = { [weak self] in
            MainActor.assumeIsolated {
                // Restarting can itself post a change; skip those (the watchdog covers the rest).
                guard let self, Date().timeIntervalSince(self.lastAudioRestart) > 2 else { return }
                self.restartAudio()
            }
        }
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        #endif

        if settings.hasOnboarded { requestNotificationPermission() }

        #if os(macOS)
        rig.rtsKeysPTT = settings.tx.pttMethod == .serialRTS
        #endif
        rig.configure(settings.rig)
        if settings.autoGrid && !isDemo { locator.startTracking() }
        startTimers()
    }

    /// Receive and transmit through the sound card; asks for the microphone.
    private func startLocalAudio() {
        AudioIO.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                // TCI chosen while the question was open: the answer no longer matters.
                guard let self, !self.usesTCI else { return }
                if !granted {
                    self.lastError = Self.microphoneMessage
                    self.lastErrorIsAudio = false
                }
                self.audio.configureSession()
                self.audio.start()
                self.audioRunning = self.audio.inputRunning
                self.clearAudioErrorIfRecovered()
                self.routeDescription = self.audio.routeDescription
                self.usbConnected = self.audio.isUSBInterfaceConnected
                self.inputGain = self.audio.inputGain
                self.adaptPTTToInterface()
            }
        }
    }

    /// Receive audio comes from the TCI link or from the sound card, never both.
    private func applyAudioSource() {
        guard usesTCI else {
            audio.externalInput = false
            startLocalAudio()
            return
        }
        audio.externalInput = true
        audio.stop()
        audioRunning = rig.isConnected
        if lastErrorIsAudio || lastError == Self.microphoneMessage {
            lastError = nil
            lastErrorIsAudio = false
        }
    }

    private func startTimers() {
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.txLoop() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.decodeLoop() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.secondLoop() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.waterfallLoop() }
        })
        for t in timers { RunLoop.main.add(t, forMode: .common) }
    }

    // MARK: Settings

    /// QMX/QDX carry TX audio over their own USB sound card and key on that audio
    /// (their Digi VOX setting), so the Digirig keying tone would only corrupt the signal.
    private func adaptPTTToInterface() {
        guard !usesTCI else { return }
        guard let name = audio.usbInterfaceName?.uppercased(),
              name.contains("QMX") || name.contains("QDX"),
              settings.tx.pttMethod == .digirigTone else { return }
        settings.tx.pttMethod = .vox
        banner = "QMX/QDX detected: PTT set to VOX. Set Digi › VOX to ON on the radio."
    }

    private func applyStationSettings() {
        station.config = settings.station
        station.submode = settings.submode
        waterfall.periodSeconds = Double(settings.submode.period)
        station.offset = settings.offset
        station.dialFrequency = settings.dialFrequency
        station.heartbeatNetworking = settings.heartbeatNetworking
        applyTCIGate()
    }

    /// Holds the station's transmit switch off while the TCI link cannot transmit, and hands frames
    /// over early enough for the radio to be keyed before the payload.
    private func applyTCIGate() {
        station.txEnabled = settings.txEnabled && (!usesTCI || rig.tciCanTransmit)
        station.txDelay = usesTCI ? max(settings.txDelay, TCI.handOverLead) : settings.txDelay
        guard usesTCI else { return }
        if audioRunning != rig.isConnected { audioRunning = rig.isConnected }
        // Without a link no audio comes to move the meters, which would go on showing the last of it.
        if !rig.isConnected, live.inputLevel != -120 {
            live.inputLevel = -120
            live.lastClip = .distantPast
        }
    }

    private func settingsChanged(from old: AppSettings) {
        applyStationSettings()
        AppClock.offset = settings.clockOffset
        if settings.clockOffset != old.clockOffset { rig.tciClockChanged() }
        audio.inputChannel = settings.inputChannel
        audio.outputLevel = settings.tx.outputLevel
        if settings.inputGain != old.inputGain {
            audio.preferredInputGain = settings.inputGain
            audio.applyInputGain()
            inputGain = audio.inputGain
        }
        waterfall.rangeDB = settings.waterfallRangeDB
        waterfall.brightness = settings.waterfallBrightness
        #if os(macOS)
        rig.rtsKeysPTT = settings.tx.pttMethod == .serialRTS
        #endif
        // Unkey the radio that is being left while it can still be reached.
        if settings.rig != old.rig, old.rig.connection == .tci || usesTCI,
           station.isTransmitting || isTuning || catPTTOn {
            // From one TCI radio to another this is a break of the link, which says so when it stops the loops.
            if old.rig.connection == .tci, usesTCI { tciBreak(nil) } else { halt() }
        }
        // Before `start()`, and with demo stations on the air, there is no audio to move.
        if started, !isDemo, (old.rig.connection == .tci) != usesTCI { applyAudioSource() }
        if settings.rig != old.rig {
            rig.configure(settings.rig)
            applyTCIGate()
            // Last, as closing the link can itself be a break.
            if old.rig.connection == .tci, !usesTCI { clearTCIMessages() }
            // Nothing is tried again without a radio or an address.
            if usesTCI, settings.rig.tciTarget == nil { tciLinkError = nil }
        }
        if settings.autoGrid != old.autoGrid, started {
            if settings.autoGrid { locator.startTracking() } else { locator.stopTracking() }
        }
        if settings.dialFrequency != old.dialFrequency, rig.isConnected, rig.frequency != settings.dialFrequency {
            rig.setFrequency(settings.dialFrequency)
        }
        #if os(macOS)
        if settings.macInputDevice != old.macInputDevice || settings.macOutputDevice != old.macOutputDevice {
            applyMacDevices()
            audio.restart()
            routeDescription = audio.routeDescription
            inputGain = audio.inputGain
        }
        #endif
        settings.save()
        refresh(force: true)
    }

    #if os(macOS)
    private func applyMacDevices() {
        let devices = MacAudioDevices.all()
        audio.inputDeviceID = devices.first { $0.name == settings.macInputDevice && $0.inputs > 0 }?.id
        audio.outputDeviceID = devices.first { $0.name == settings.macOutputDevice && $0.outputs > 0 }?.id
    }
    #endif

    /// Set the audio offset (Hz) where we transmit and listen.
    func setOffset(_ hz: Int) {
        let bw = settings.submode.bandwidth
        settings.offset = max(100, min(3000 - bw, hz))
    }

    /// Move to a tapped waterfall position, snapping onto a recently decoded
    /// signal under the finger. A fingertip spans ~30 Hz on a phone, far wider
    /// than the ±10 Hz window the conversation pane listens to.
    func tuneNear(_ hz: Double) {
        let bw = settings.submode.bandwidth
        let slop = 25.0
        let signals = bandRows.map { ($0.offset, $0.submode.bandwidth) }
            + live.markers.map { (Int($0.frequency.rounded()), $0.bandwidth) }
        let hit = signals
            .filter { hz >= Double($0.0) - slop && hz <= Double($0.0 + $0.1) + slop }
            .min { abs(Double($0.0 + $0.1 / 2) - hz) < abs(Double($1.0 + $1.1 / 2) - hz) }
        setOffset(hit?.0 ?? Int((hz - Double(bw) / 2).rounded()))
    }

    /// Listen on a band line's offset and select its sender, so the rest of
    /// that QSO lands in the conversation pane.
    func join(_ line: ConversationLine) {
        setOffset(line.offset)
        if let call = Self.sender(of: line) { selectedCallsign = call }
    }

    static func sender(of line: ConversationLine) -> String? {
        guard let colon = line.text.firstIndex(of: ":") else { return nil }
        let call = String(line.text[..<colon]).trimmingCharacters(in: .whitespaces)
        return Varicode.parseCallsigns(call).first == call ? call : nil
    }

    func setDial(_ hz: UInt64) {
        settings.dialFrequency = hz
    }

    /// Save a dial frequency under a label, replacing any entry already on it.
    func saveFrequency(_ hz: UInt64, label: String, replacing id: UUID? = nil) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = settings.customFrequencies.filter { $0.id != id && $0.frequency != hz }
        list.append(SavedFrequency(id: id ?? UUID(), frequency: hz, label: label))
        settings.customFrequencies = list
    }

    func deleteFrequency(_ id: UUID) {
        settings.customFrequencies.removeAll { $0.id == id }
    }

    // MARK: Transmit

    @discardableResult
    func send(_ text: String) -> Bool {
        applyTCIGate()
        let ok = station.send(text.uppercased())
        if !ok && settings.station.callsign.isEmpty {
            lastError = "Set your callsign in Settings first."
            lastErrorIsAudio = false
        }
        if !ok && usesTCI && !rig.tciCanTransmit { showTCIRefusal() }
        refresh(force: true)
        return ok
    }

    private func showTCIRefusal() {
        showTCIMessage(rig.isConnected ? TCIMessage.cannotTransmit : TCIMessage.notConnected)
    }

    /// How the link is goes beside `lastError`, so that it can clear by itself without taking a
    /// message about a transmission with it.
    private func showTCIMessage(_ message: String) {
        if Self.tciTransmitMessages.contains(message) {
            lastError = message
            lastErrorIsAudio = false
        } else {
            tciLinkError = message
        }
    }

    private func clearTCIMessages() {
        tciLinkError = nil
        tciLoopsNotice = nil
        if let lastError, Self.tciTransmitMessages.contains(lastError) { self.lastError = nil }
    }

    /// True, having said why, when TCI is in use and cannot transmit now.
    private func refusedByTCI() -> Bool {
        applyTCIGate()
        guard usesTCI, !rig.tciCanTransmit else { return false }
        showTCIRefusal()
        return true
    }

    func sendCQ() {
        if refusedByTCI() { return }
        station.sendCQ()
        refresh(force: true)
    }

    func toggleHeartbeat() {
        if !station.heartbeatLoopActive, refusedByTCI() { return }
        station.setHeartbeatLoop(!station.heartbeatLoopActive)
        refresh(force: true)
    }

    func toggleCQLoop() {
        if !station.cqLoopActive, refusedByTCI() { return }
        station.setCQLoop(!station.cqLoopActive)
        refresh(force: true)
    }

    func halt() {
        station.haltTransmit()
        audio.stopTransmit()
        stopTune()
        if catPTTOn || keysOverTCI { keyPTT(false) }
        rig.tciPrepare(nil)
        if station.isTransmitting { station.transmissionFinished() }
        refresh(force: true)
    }

    private var isLooping: Bool { station.heartbeatLoopActive || station.cqLoopActive }

    /// The TCI link cut a transmission short or was lost, its server forbade the rest of a message,
    /// or it is about to be closed (`reason` nil).
    /// Nothing queued before that is sent after it. Losing the link while keyed calls this twice, with
    /// the same reason; the second call finds nothing queued and the loops off, and leaves both notices alone.
    private func tciBreak(_ reason: String?) {
        let wasLooping = isLooping
        let hadMessage = station.isMessageQueuedForTransmit || !station.txMessageQueue.isEmpty
        halt()
        if let reason { showTCIMessage(reason) }
        // The chat shows the message as sent. A reason about the transmission says already that it was not.
        if hadMessage, usesTCI, !Self.tciTransmitMessages.contains(reason ?? "") { showTCIMessage(TCIMessage.cutShort) }
        if wasLooping { tciLoopsNotice = TCIMessage.loopsStopped }
    }

    func startTune() {
        guard settings.txEnabled else { return }
        if refusedByTCI() { return }
        isTuning = true
        if usesTCI {
            rig.tciPrepare(tciTuneFeed())
        } else {
            audio.tune(frequency: Double(settings.offset), settings: settings.tx)
        }
        keyPTT(true)
    }

    /// The tone of `AudioIO.tune`, at the link's rate.
    private func tciTuneFeed() -> TCITxFeed {
        let rate = rig.tciStreamRate
        let n = Int(rate)
        // Integer number of cycles so the loop is seamless.
        let cycles = Double(settings.offset)
        let tone = (0..<n).map { Float(sin(2 * Double.pi * cycles * Double($0) / Double(n))) }
        return TCITxFeed(payload: tone, payloadStart: AppClock.nowSeconds() + TCI.keyLeadFloor, rate: rate, tail: 0, loops: true)
    }

    func stopTune() {
        guard isTuning else { return }
        isTuning = false
        audio.stopTransmit()
        keyPTT(false)
        rig.tciPrepare(nil)
    }

    func approve(_ r: PendingReply) {
        if refusedByTCI() { return }
        station.approvePendingReply(r.id)
        refresh(force: true)
    }

    func reject(_ r: PendingReply) {
        station.rejectPendingReply(r.id)
        refresh(force: true)
    }

    func markRead(_ m: InboxMessage) {
        if m.type == "UNREAD" { station.inbox.setType(m.id, "READ") }
    }

    func deleteMessage(_ m: InboxMessage) {
        station.inbox.delete(m.id)
    }

    /// Why `to` can't hold a message stored here, or nil when it can.
    func storeRecipientProblem(_ to: String) -> String? {
        JS8Station.storeRecipientProblem(to, mycall: settings.station.callsign)
    }

    /// JS8Call's "Store Message…": hold a message here for `to`; nothing is sent.
    @discardableResult
    func storeMessage(for to: String, text: String) -> Int? {
        station.storeMessage(to: to, text: text)
    }

    func preview(_ text: String) -> [DecodedText] { station.preview(text.uppercased()) }

    /// The radio in use is keyed over TCI. While the connection is being changed this is still the
    /// old one, which is the one to unkey. The link must get every unkeying, whether or not the app
    /// counts itself keyed.
    private var keysOverTCI: Bool { rig.connection == .tci }

    private func keyPTT(_ on: Bool) {
        catPTTOn = on
        if keysOverTCI { return rig.setPTT(on) }
        switch settings.tx.pttMethod {
        case .cat: rig.setPTT(on)
        case .serialRTS: rig.setRTS(on)
        case .serialDTR: rig.setDTR(on)
        default: break
        }
    }

    private func txLoop() {
        let now = AppClock.now()
        // The link does not say when only the server's permission to transmit changes.
        applyTCIGate()
        // Permission was withdrawn with frames still to send. They must not go out by themselves when
        // it returns. The break empties the queue, so this comes once.
        if usesTCI, rig.isConnected, !rig.tciCanTransmit, !station.isTransmitting, station.isMessageQueuedForTransmit {
            tciBreak(TCIMessage.cannotTransmit)
        }
        if !isTuning, let req = station.pollTransmit(now: now) {
            if usesTCI {
                rig.tciPrepare(tciFeed(for: req))
            } else if !isDemo {
                audio.transmit(req, settings: settings.tx)
            }
            txText = req.displayText
            refresh(force: true)
        }
        if let tx = station.currentTx {
            let payloadStart = tx.periodStart.timeIntervalSince1970 + Double(tx.submode.startDelayMS) / 1000
            let t = now.timeIntervalSince1970
            let lead = usesTCI ? max(settings.tx.leadTime, TCI.keyLeadFloor) : settings.tx.leadTime
            if !catPTTOn && t >= payloadStart - lead {
                keyPTT(true)
            }
            let end = payloadStart + tx.submode.dataDuration + settings.tx.tailTime
            let isPlaying = usesTCI ? rig.tciIsFeeding(now: t) : audio.isPlaying
            // The time limit also ends a TCI transmission whose server stops taking audio.
            if !isPlaying && t >= payloadStart || t > end + 1.0 {
                if catPTTOn || keysOverTCI { keyPTT(false) }
                audio.stopTransmit()
                rig.tciPrepare(nil)
                station.transmissionFinished()
                txText = ""
                refresh(force: true)
            }
        }
        let tx = station.isTransmitting || isTuning
        if tx != isTransmitting { isTransmitting = tx }
    }

    /// What `AudioIO.transmit` schedules, for the TCI link: no keying tone, and at the link's rate.
    private func tciFeed(for req: TxRequest) -> TCITxFeed {
        let rate = rig.tciStreamRate
        let payload = JS8Modulator.synthesize(tones: req.tones, frequency: Double(req.offset), submode: req.submode,
                                              sampleRate: rate, amplitude: 1)
        return TCITxFeed(payload: payload,
                         payloadStart: req.periodStart.timeIntervalSince1970 + Double(req.submode.startDelayMS) / 1000,
                         rate: rate, tail: settings.tx.tailTime)
    }

    // MARK: Receive

    private func decodeLoop() {
        let now = AppClock.nowSeconds()
        let modes: [JS8Submode] = settings.decodeAllSpeeds ? JS8Submode.allCases : [settings.submode]
        for mode in modes {
            let p = Double(mode.period)
            let periodStart = (now / p).rounded(.down) * p
            let readyAt = periodStart + Double(mode.samplesNeeded) / 12000 + 0.05
            guard now >= readyAt, lastDecodedPeriod[mode] != periodStart else { continue }
            lastDecodedPeriod[mode] = periodStart
            if !station.shouldDecode(now: AppClock.now()) { continue }
            if !isDemo, let s = station.lastTxStart?.timeIntervalSince1970, s >= periodStart - 1, s <= readyAt { continue }
            if decodesInFlight > 4 { continue }
            let samples = audio.ring.read(start: Int64(periodStart * 12000), count: mode.samplesNeeded)
            let nfqso = settings.offset
            let dial = settings.dialFrequency
            let decoder = decoders[mode] ?? JS8ModeDecoder(submode: mode)
            decoders[mode] = decoder
            decodesInFlight += 1
            let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
            decodeQueue.async { [weak self] in
                let t0 = Date()
                var results: [JS8RawDecode] = []
                samples.withUnsafeBufferPointer { buf in
                    _ = decoder.decode(samples: buf, nfqso: nfqso) { results.append($0) }
                }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                NSLog("JS8 decode %@: %d frame(s) in %d ms (rms %.0f)", mode.name, results.count, ms, rms)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.decodesInFlight -= 1
                    self.lastDecodeInfo = "\(mode.name): \(results.count) in \(ms) ms"
                    self.handleDecodes(results, dial: dial)
                }
            }
        }
    }

    private func handleDecodes(_ results: [JS8RawDecode], dial: UInt64) {
        guard !results.isEmpty else { return }
        for r in results {
            station.handleDecode(r, dial: dial)
            let text = DecodedText(r)
            let label = text.isCompound ? text.compoundCall : (text.directed.first ?? String(text.message.prefix(10)))
            live.markers.append(DecodeMarker(frequency: r.frequency, bandwidth: r.submode.bandwidth, label: label,
                                        date: Date(), submode: r.submode))
            recentDT.append(r.dt)
        }
        decodeCount += results.count
        if recentDT.count > 40 { recentDT.removeFirst(recentDT.count - 40) }
        averageDT = recentDT.isEmpty ? 0 : recentDT.sorted()[recentDT.count / 2]
        live.markers.removeAll { Date().timeIntervalSince($0.date) > 45 }
        station.processActivity()
        refresh(force: true)
    }

    /// Shift the clock by the median decode time offset.
    func syncClockToDecodes() {
        guard !recentDT.isEmpty else { return }
        settings.clockOffset -= Double(averageDT)
        recentDT.removeAll()
        averageDT = 0
        banner = String(format: "Clock adjusted to %+.2f s", settings.clockOffset)
    }

    /// Restart both audio engines and refresh what the UI shows about the route.
    private func restartAudio() {
        guard !usesTCI else { return }
        lastAudioRestart = Date()
        audio.restart()
        audioRunning = audio.inputRunning
        clearAudioErrorIfRecovered()
        routeDescription = audio.routeDescription
        usbConnected = audio.isUSBInterfaceConnected
        inputGain = audio.inputGain
    }

    private func secondLoop() {
        // Watchdog: iOS can stop the engines without a notification we act on;
        // without this only relaunching the app brings receive and transmit back.
        if audio.isStalled, Date().timeIntervalSince(lastAudioRestart) > 10 {
            NSLog("JS8 audio stalled; restarting engines")
            restartAudio()
        }
        station.tick()
        live.markers.removeAll { Date().timeIntervalSince($0.date) > 45 }
        refresh()
    }

    private func waterfallLoop() {
        live.waterfallImage = waterfall.makeImage()
        live.spectrum = waterfall.latestSpectrum
        live.periodMarks = waterfall.periodMarks
    }

    func refresh(force: Bool = false) {
        if !force && Date().timeIntervalSince(lastRefresh) < 0.5 { return }
        lastRefresh = Date()
        bandRows = station.bandActivityRows(now: AppClock.now())
        calls = station.callActivity.values.sorted { $0.utc > $1.utc }
        conversation = station.conversation
        bandConversation = station.bandConversation
        checkWatchList()
        pendingReplies = station.pendingReplies
        queuedFrames = station.txFramesRemaining
        heartbeatLoop = station.heartbeatLoopActive
        if station.draftText != draft { draft = station.draftText }
        cqLoop = station.cqLoopActive
        // Keep settings mirrors in sync with automatic offset changes.
        if station.offset != settings.offset && !station.isMessageQueuedForTransmit {
            settings.offset = station.offset
        }
    }

    func dismissError() { lastError = nil }
    func dismissTCILinkError() { tciLinkError = nil }
    func dismissTCILoopsNotice() { tciLoopsNotice = nil }

    /// Drops an audio error from the banner once input is running again.
    private func clearAudioErrorIfRecovered() {
        guard audio.inputRunning, lastErrorIsAudio else { return }
        lastError = nil
        lastErrorIsAudio = false
    }

    func clearConversation() {
        station.clearConversation()
        refresh(force: true)
    }

    func clearBandConversation() {
        station.clearBandConversation()
        refresh(force: true)
    }

    func clearBand() {
        station.clearBandActivity()
        refresh(force: true)
    }

    // MARK: Notifications

    func requestNotificationPermission() {
        guard settings.notificationsEnabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notify(_ kind: StationNotification, _ text: String) {
        switch kind {
        case .directed, .inbox:
            postNotification(title: kind == .inbox ? "New JS8 message" : "JS8 directed message", body: text)
        default:
            break
        }
    }

    /// At most one notification per watch term in this long, so a busy net doesn't flood the lock screen.
    private static let watchAlertInterval: TimeInterval = 600

    /// Notifies (in the background) when a new band chat line matches the watch list.
    /// Lines addressed to us are left to the directed-message notification.
    private func checkWatchList() {
        let mycall = settings.station.callsign
        for line in bandConversation where !line.isTx && !watchSeenLines.contains(line.id) {
            guard let item = settings.watch(matching: line.text) else { continue }
            watchSeenLines.insert(line.id)
            if !mycall.isEmpty && line.text.contains(" \(mycall)") { continue }
            guard settings.watchNotify else { continue }
            let now = Date()
            if let last = watchLastAlert[item.term], now.timeIntervalSince(last) < Self.watchAlertInterval { continue }
            if postNotification(title: "Heard \(item.term)", body: line.text) { watchLastAlert[item.term] = now }
        }
        if watchSeenLines.count > bandConversation.count {
            watchSeenLines.formIntersection(bandConversation.map(\.id))
        }
    }

    /// Posts a local notification if they're on and the app isn't in front.
    @discardableResult
    private func postNotification(title: String, body: String) -> Bool {
        #if os(iOS)
        let background = UIApplication.shared.applicationState != .active
        #else
        let background = true
        #endif
        guard settings.notificationsEnabled, background else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        return true
    }
}
