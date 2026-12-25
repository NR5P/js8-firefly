import AVFoundation
import Foundation
import JS8Core
import os

/// How the transmitter is keyed.
enum PTTMethod: String, Codable, CaseIterable, Identifiable {
    /// Digirig Lite "PTT by tone": JS8 audio on the left channel, a keying
    /// tone on the right channel which drives the Digirig's PTT circuit.
    case digirigTone
    /// Audio on both channels; the interface or radio keys on audio (VOX),
    /// e.g. Digirig VOX, QMX/QDX digi mode, or radio VOX.
    case vox
    /// PTT command through the configured rig control (CAT / rigctld / flrig).
    case cat
    /// RTS line of a serial port (e.g. Digirig Mobile on a Mac).
    case serialRTS
    /// DTR line of a serial port.
    case serialDTR
    /// No keying (receive-only or external PTT).
    case none

    var id: String { rawValue }

    static var available: [PTTMethod] {
        #if os(macOS)
        return allCases
        #else
        return allCases.filter { $0 != .serialRTS && $0 != .serialDTR }
        #endif
    }

    var title: String {
        switch self {
        case .digirigTone: return "Digirig Lite – PTT tone (right ch.)"
        case .vox: return "VOX – audio on both channels"
        case .cat: return "CAT / rig control command"
        case .serialRTS: return "Serial RTS (Digirig Mobile on Mac)"
        case .serialDTR: return "Serial DTR"
        case .none: return "None (receive only)"
        }
    }
}

/// Audio settings that the render thread reads.
struct TxAudioSettings: Sendable, Equatable, Codable {
    var pttMethod: PTTMethod = .digirigTone
    var toneFrequency: Double = 1000
    var toneLevel: Float = 0.7
    var leadTime: Double = 0.15
    var tailTime: Double = 0.10
    var outputLevel: Float = 0.5
    var swapChannels = false
}

/// One transmission prepared for the render thread.
final class TxPlayback: @unchecked Sendable {
    let payload: [Float]
    let payloadStart: Double      // UTC seconds of payload sample 0
    let settings: TxAudioSettings
    let rate: Double
    let isTune: Bool
    var cursor: Int?              // render-thread state
    var tonePhase: Double = 0
    var finished = false

    init(payload: [Float], payloadStart: Double, settings: TxAudioSettings, rate: Double, isTune: Bool = false) {
        self.payload = payload
        self.payloadStart = payloadStart
        self.settings = settings
        self.rate = rate
        self.isTune = isTune
    }
}

/// Audio input (receive) and output (transmit) using two AVAudioEngines so
/// that input and output can live on different devices (useful on macOS).
final class AudioIO: @unchecked Sendable {
    let ring = RxRingBuffer()
    let spectrum = SpectrumAnalyzer()

    private let inputEngine = AVAudioEngine()
    private let outputEngine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var converter: AVAudioConverter?
    private let processingQueue = DispatchQueue(label: "js8.audio.rx", qos: .userInitiated)
    private let txLock = OSAllocatedUnfairLock<TxPlayback?>(initialState: nil)
    private var outputRate: Double = 48000
    private let outputLevelLock = OSAllocatedUnfairLock<Float>(initialState: 0.5)
    private var renderOutputLevel: Float = 0.5   // render-thread copy
    private(set) var inputRunning = false
    private(set) var outputRunning = false
    /// Set once audio has been started with microphone permission; from then on the
    /// watchdog keeps retrying while input isn't running, including when the very first
    /// start failed (iOS can hand over an empty input format at launch). Never set
    /// without permission, so a denied microphone isn't retried forever.
    private var wantsAudio = false
    /// True while input is failing for want of a usable format, so watchdog retries
    /// don't re-raise the same error every few seconds.
    private var reportedNoInput = false

    static var hasRecordPermission: Bool {
        #if os(iOS)
        return AVAudioApplication.shared.recordPermission == .granted
        #else
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #endif
    }

    /// Input channel: 0 = left, 1 = right, -1 = mix.
    var inputChannel = 0
    /// dBFS of the most recent input block.
    private(set) var inputLevel: Float = -120
    /// RMS level (dBFS) and peak sample (0...1) of each input block.
    var onInputLevel: ((Float, Float) -> Void)?
    /// Hardware input gain (0...1) to apply when the interface exposes one.
    var preferredInputGain: Float?

    /// TX audio level, applied immediately, including to a transmission in progress.
    var outputLevel: Float {
        get { outputLevelLock.withLock { $0 } }
        set { outputLevelLock.withLock { $0 = newValue } }
    }
    var onError: ((String) -> Void)?
    /// Called on the main queue when either engine stopped itself after a hardware
    /// configuration change (e.g. the USB interface changing sample rate or channels).
    /// The engines stay stopped until `restart()`.
    var onConfigurationChange: (() -> Void)?
    private var observingConfiguration = false
    /// True while receive audio comes from outside (TCI): the engines are not started and never count as stalled.
    var externalInput = false
    /// The stream `writeExternal` is in the middle of. Used on `processingQueue` only.
    private var externalStream: ExternalStream?

    /// True when the input engine should be delivering audio but no samples have
    /// arrived for a few seconds, or either engine has stopped on its own.
    var isStalled: Bool {
        guard wantsAudio, !externalInput else { return false }
        if !inputRunning || !inputEngine.isRunning || (outputRunning && !outputEngine.isRunning) { return true }
        let latest = ring.latestIndex
        return latest < 0 || AppClock.nowSeconds() * Double(RxRingBuffer.rate) - Double(latest) > 3 * Double(RxRingBuffer.rate)
    }

    #if os(macOS)
    var inputDeviceID: AudioDeviceID?
    var outputDeviceID: AudioDeviceID?
    #endif

    // MARK: Session (iOS)

    /// Returns false when the session couldn't be set up or activated, in which case the engines must not be started.
    @discardableResult
    func configureSession() -> Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            if let usb = session.availableInputs?.first(where: { $0.portType == .usbAudio }) {
                try session.setPreferredInput(usb)
            }
            if session.maximumOutputNumberOfChannels >= 2 {
                try? session.setPreferredOutputNumberOfChannels(2)
            }
        } catch {
            onError?("Audio session: \(error.localizedDescription)")
            return false
        }
        #endif
        return true
    }

    static func requestRecordPermission(_ done: @escaping (Bool) -> Void) {
        #if os(iOS)
        AVAudioApplication.requestRecordPermission { done($0) }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { done($0) }
        default: done(false)
        }
        #endif
    }

    /// Human readable description of the current route.
    var routeDescription: String {
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute
        let ins = route.inputs.map(\.portName).joined(separator: ", ")
        let outs = route.outputs.map { "\($0.portName) (\($0.channels?.count ?? 0) ch)" }.joined(separator: ", ")
        return "In: \(ins.isEmpty ? "–" : ins)  •  Out: \(outs.isEmpty ? "–" : outs)"
        #else
        let i = inputDeviceID.flatMap { MacAudioDevices.name(of: $0) } ?? "System default"
        let o = outputDeviceID.flatMap { MacAudioDevices.name(of: $0) } ?? "System default"
        return "In: \(i)  •  Out: \(o)"
        #endif
    }

    var isUSBInterfaceConnected: Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .usbAudio }
        #else
        return [inputDeviceID, outputDeviceID].compactMap { $0 }.contains { MacAudioDevices.isUSB($0) }
        #endif
    }

    /// Name of the connected USB audio interface, if any (e.g. "QMX Transceiver").
    var usbInterfaceName: String? {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.inputs.first { $0.portType == .usbAudio }?.portName
        #else
        return [inputDeviceID, outputDeviceID].compactMap { $0 }.first { MacAudioDevices.isUSB($0) }.flatMap { MacAudioDevices.name(of: $0) }
        #endif
    }

    /// Current hardware input gain, or nil if this interface doesn't expose one.
    var inputGain: Float? {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return session.isInputGainSettable ? session.inputGain : nil
        #else
        return (inputDeviceID ?? MacAudioDevices.defaultInput()).flatMap { MacAudioDevices.inputVolume(of: $0) }
        #endif
    }

    func applyInputGain() {
        guard let gain = preferredInputGain else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.isInputGainSettable { try? session.setInputGain(gain) }
        #else
        if let id = inputDeviceID ?? MacAudioDevices.defaultInput() { MacAudioDevices.setInputVolume(of: id, gain) }
        #endif
    }

    // MARK: Start / stop

    func start() {
        guard !externalInput else { return }
        if Self.hasRecordPermission { wantsAudio = true }
        observeConfigurationChanges()
        applyInputGain()
        startInput()
        startOutput()
    }

    private func observeConfigurationChanges() {
        guard !observingConfiguration else { return }
        observingConfiguration = true
        for engine in [inputEngine, outputEngine] {
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                   queue: .main) { [weak self] _ in
                self?.onConfigurationChange?()
            }
        }
    }

    func stop() {
        // Nothing to stop, and asking a fresh engine for its input node may ask for the microphone.
        if externalInput, !inputRunning, !outputRunning { return }
        inputEngine.inputNode.removeTap(onBus: 0)
        inputEngine.stop()
        outputEngine.stop()
        inputRunning = false
        outputRunning = false
    }

    func restart() {
        stop()
        guard !externalInput else { return }
        // In the background iOS may refuse to activate the session; leave the engines
        // stopped and let the watchdog retry rather than tapping a dead input.
        guard configureSession() else {
            NSLog("JS8 audio session unavailable; engines left stopped")
            return
        }
        start()
    }

    private func startInput() {
        let input = inputEngine.inputNode
        #if os(macOS)
        if let id = inputDeviceID {
            do { try input.auAudioUnit.setDeviceID(id) } catch { onError?("Input device: \(error.localizedDescription)") }
        }
        #endif
        // installTap raises an uncatchable exception when the tap format doesn't match the
        // hardware, which happens if the route or session changed under a stopped engine.
        var hwFormat = input.outputFormat(forBus: 0)
        let deviceFormat = input.inputFormat(forBus: 0)
        #if os(macOS)
        // After setDeviceID the node's output keeps the previous device's format until the
        // engine starts (1 ch / 48 kHz from the built-in mic vs 2 ch / 44.1 kHz from a radio's
        // USB codec); the tap accepts the device's own format, which also keeps both channels
        // selectable. The converter below resamples whatever rate the device runs at.
        if deviceFormat.sampleRate > 0, deviceFormat.channelCount > 0 { hwFormat = deviceFormat }
        #endif
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              hwFormat.sampleRate == deviceFormat.sampleRate,
              hwFormat.channelCount == deviceFormat.channelCount else {
            NSLog("JS8 audio input not started: tap %@, device %@", hwFormat, deviceFormat)
            if !reportedNoInput {
                reportedNoInput = true
                onError?("No audio input available")
            }
            return
        }
        reportedNoInput = false
        let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false)!
        let rxFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(RxRingBuffer.rate), channels: 1, interleaved: false)!
        converter = AVAudioConverter(from: monoFormat, to: rxFormat)
        converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { [weak self] buffer, when in
            self?.handleInput(buffer, when: when, monoFormat: monoFormat, rxFormat: rxFormat)
        }
        do {
            inputEngine.prepare()
            try inputEngine.start()
            inputRunning = true
            wantsAudio = true
        } catch {
            onError?("Input start: \(error.localizedDescription)")
        }
    }

    private func handleInput(_ buffer: AVAudioPCMBuffer, when: AVAudioTime, monoFormat: AVAudioFormat, rxFormat: AVAudioFormat) {
        guard let converter, let src = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        mono.frameLength = AVAudioFrameCount(frames)
        let dst = mono.floatChannelData![0]
        let ch = inputChannel
        var sumsq: Float = 0
        var peak: Float = 0
        for i in 0..<frames {
            var v: Float
            if ch < 0 || channels == 1 {
                v = 0
                for c in 0..<channels { v += src[c][i] }
                v /= Float(channels)
            } else {
                v = src[min(ch, channels - 1)][i]
            }
            dst[i] = v
            sumsq += v * v
            peak = max(peak, abs(v))
        }
        let level = 10 * log10f(max(sumsq / Float(max(frames, 1)), 1e-12))
        inputLevel = level

        // Capture time of the first sample in UTC.
        var time = AppClock.nowSeconds() - Double(frames) / buffer.format.sampleRate
        if when.isHostTimeValid {
            let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
            time = AppClock.nowSeconds() - (hostNow - AVAudioTime.seconds(forHostTime: when.hostTime))
        }
        #if os(iOS)
        time -= AVAudioSession.sharedInstance().inputLatency
        #endif

        let outCapacity = AVAudioFrameCount(Double(frames) * rxFormat.sampleRate / monoFormat.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: rxFormat, frameCapacity: outCapacity) else { return }
        var consumed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return mono
        }
        let n = Int(out.frameLength)
        guard n > 0, let p = out.floatChannelData?[0] else { return }
        // Scale to 16-bit sample units like JS8Call's int16 buffer.
        var scaled = [Float](repeating: 0, count: n)
        for i in 0..<n { scaled[i] = p[i] * 32767 }
        processingQueue.async { [weak self] in
            guard let self else { return }
            scaled.withUnsafeBufferPointer { bp in
                self.ring.write(bp, time: time)
                self.spectrum.process(bp)
            }
            self.onInputLevel?(level, peak)
        }
    }

    // MARK: Receive audio from outside

    private struct ExternalStream {
        let rate: Double
        let converter: AVAudioConverter?   // nil at the ring's own rate
        /// UTC seconds where the next block starts if it follows on.
        var end: Double
        /// Seconds of audio the converter has taken in and not given out yet.
        var heldBack = 0.0
    }

    /// Receive audio from outside: mono, -1...1, at `rate`, its first sample captured at `time` (UTC seconds).
    func writeExternal(_ samples: [Float], rate: Double, time: Double) {
        processingQueue.async { [weak self] in
            guard let self, self.externalInput, !samples.isEmpty else { return }
            if let stream = self.externalStream, stream.rate == rate, abs(time - stream.end) < 0.001 {
                // Follows on: the converter carries over.
            } else {
                guard let stream = Self.externalStream(rate: rate, time: time) else { return }
                self.externalStream = stream
                // The ring joins audio less than 600 samples off onto what it has, which would keep a
                // small jump as a timing error. Its place moved far off, it takes the next write's time.
                self.ring.write(UnsafeBufferPointer(start: nil, count: 0), time: time + 1)
            }
            // The converter adds no delay but keeps the newest samples until the next block, so what
            // comes out starts that much before `time`.
            let start = time - (self.externalStream?.heldBack ?? 0)
            let converted = self.convertExternal(samples)
            self.externalStream?.end = time + Double(samples.count) / rate
            guard !converted.isEmpty else { return }

            var sumsq: Float = 0
            var peak: Float = 0
            for v in samples {
                sumsq += v * v
                peak = max(peak, abs(v))
            }
            let level = 10 * log10f(max(sumsq / Float(samples.count), 1e-12))
            self.inputLevel = level
            // Scale to 16-bit sample units, as `handleInput` does.
            let scaled = converted.map { $0 * 32767 }
            scaled.withUnsafeBufferPointer { bp in
                self.ring.write(bp, time: start)
                self.spectrum.process(bp)
            }
            self.onInputLevel?(level, peak)
        }
    }

    /// A stream that starts at `time`, or nil when `rate` cannot be converted.
    private static func externalStream(rate: Double, time: Double) -> ExternalStream? {
        let ringRate = Double(RxRingBuffer.rate)
        if rate == ringRate { return ExternalStream(rate: rate, converter: nil, end: time) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let rxFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: ringRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: rxFormat) else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        return ExternalStream(rate: rate, converter: converter, end: time)
    }

    /// What `externalStream` gives out at the ring's rate for the next block; may be empty.
    private func convertExternal(_ samples: [Float]) -> [Float] {
        guard let stream = externalStream, let converter = stream.converter else { return samples }
        let ringRate = Double(RxRingBuffer.rate)
        let taken = stream.heldBack + Double(samples.count) / stream.rate
        guard let block = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(taken * ringRate + 64)),
              let src = block.floatChannelData?[0], let dst = out.floatChannelData?[0] else { return [] }
        block.frameLength = AVAudioFrameCount(samples.count)
        for i in samples.indices { src[i] = samples[i] }
        var consumed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return block
        }
        guard status != .error else {
            externalStream = nil   // the next block starts anew
            return []
        }
        let n = Int(out.frameLength)
        externalStream?.heldBack = taken - Double(n) / ringRate
        return Array(UnsafeBufferPointer(start: dst, count: n))
    }

    private func startOutput() {
        let output = outputEngine.outputNode
        #if os(macOS)
        if let id = outputDeviceID {
            do { try output.auAudioUnit.setDeviceID(id) } catch { onError?("Output device: \(error.localizedDescription)") }
        }
        #endif
        let hw = output.outputFormat(forBus: 0)
        outputRate = hw.sampleRate > 0 ? hw.sampleRate : 48000
        let channels = AVAudioChannelCount(max(1, min(2, Int(hw.channelCount))))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: channels, interleaved: false)!

        if let old = sourceNode { outputEngine.detach(old) }
        let node = AVAudioSourceNode(format: format) { [weak self] _, timestamp, frameCount, abl -> OSStatus in
            self?.render(timestamp: timestamp, frames: Int(frameCount), abl: abl) ?? noErr
        }
        sourceNode = node
        outputEngine.attach(node)
        outputEngine.connect(node, to: outputEngine.mainMixerNode, format: format)
        outputEngine.mainMixerNode.outputVolume = 1
        do {
            outputEngine.prepare()
            try outputEngine.start()
            outputRunning = true
        } catch {
            onError?("Output start: \(error.localizedDescription)")
        }
    }

    // MARK: Transmit

    var outputSampleRate: Double { outputRate }

    /// Schedule a frame. The payload starts at `periodStart + startDelay`.
    func transmit(_ req: TxRequest, settings: TxAudioSettings) {
        let payload = JS8Modulator.synthesize(tones: req.tones, frequency: Double(req.offset), submode: req.submode,
                                              sampleRate: outputRate, amplitude: 1)
        let start = req.periodStart.timeIntervalSince1970 + Double(req.submode.startDelayMS) / 1000
        txLock.withLock { $0 = TxPlayback(payload: payload, payloadStart: start, settings: settings, rate: outputRate) }
    }

    /// Continuous carrier at `frequency` for tuning, until `stopTransmit()`.
    func tune(frequency: Double, settings: TxAudioSettings) {
        let seconds = 1.0
        let n = Int(outputRate * seconds)
        var tone = [Float](repeating: 0, count: n)
        // Integer number of cycles so the loop is seamless.
        let cycles = (frequency * seconds).rounded()
        for i in 0..<n { tone[i] = Float(sin(2 * Double.pi * cycles * Double(i) / Double(n))) }
        let samples = tone
        txLock.withLock { $0 = TxPlayback(payload: samples, payloadStart: AppClock.nowSeconds() + settings.leadTime, settings: settings, rate: outputRate, isTune: true) }
    }

    func stopTransmit() {
        txLock.withLock { $0 = nil }
    }

    /// True while audio (including PTT tail) is still being produced.
    var isPlaying: Bool {
        txLock.withLock { p in p.map { !$0.finished } ?? false }
    }

    /// UTC seconds when the current transmission's audio ends (incl. tail).
    var playbackEnd: Double? {
        txLock.withLock { p in
            guard let p, !p.isTune else { return nil }
            return p.payloadStart + Double(p.payload.count) / p.rate + p.settings.tailTime
        }
    }

    private func render(timestamp: UnsafePointer<AudioTimeStamp>, frames: Int, abl: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        for b in buffers {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
        }
        guard let playback = txLock.withLockIfAvailable({ $0 }) ?? nil, !playback.finished else { return noErr }

        let rate = playback.rate
        let s = playback.settings
        if let l = outputLevelLock.withLockIfAvailable({ $0 }) { renderOutputLevel = l }
        let level = renderOutputLevel
        if playback.cursor == nil {
            var wall = AppClock.nowSeconds()
            if timestamp.pointee.mFlags.contains(.hostTimeValid) {
                let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                wall = AppClock.nowSeconds() + (AVAudioTime.seconds(forHostTime: timestamp.pointee.mHostTime) - hostNow)
            }
            #if os(iOS)
            wall += AVAudioSession.sharedInstance().outputLatency
            #endif
            playback.cursor = Int(((wall - playback.payloadStart) * rate).rounded())
        }
        var cursor = playback.cursor!
        let leadFrames = Int(s.leadTime * rate)
        let tailFrames = Int(s.tailTime * rate)
        let count = playback.payload.count
        let endFrame = playback.isTune ? Int.max : count + tailFrames
        let ramp = max(1, Int(0.004 * rate))
        let dphi = 2 * Double.pi * s.toneFrequency / rate

        let left = buffers.count > 0 ? buffers[0].mData?.assumingMemoryBound(to: Float.self) : nil
        let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil

        for i in 0..<frames {
            var payload: Float = 0
            if cursor >= 0 && cursor < count {
                payload = playback.payload[cursor] * level
            } else if playback.isTune && cursor >= 0 {
                payload = playback.payload[cursor % count] * level
            }
            var tone: Float = 0
            if s.pttMethod == .digirigTone && cursor >= -leadFrames && cursor < endFrame {
                let fromStart = cursor + leadFrames
                let toEnd = playback.isTune ? Int.max : endFrame - cursor   // tune never ends; avoid Int.max overflow
                let env = Float(min(1, Double(min(fromStart, toEnd)) / Double(ramp)))
                tone = Float(sin(playback.tonePhase)) * s.toneLevel * env
                playback.tonePhase += dphi
                if playback.tonePhase > 2 * Double.pi { playback.tonePhase -= 2 * Double.pi }
            }
            if let right {
                switch s.pttMethod {
                case .digirigTone:
                    let (l, r) = s.swapChannels ? (tone, payload) : (payload, tone)
                    left?[i] = l
                    right[i] = r
                default:
                    left?[i] = payload
                    right[i] = payload
                }
            } else {
                left?[i] = payload
            }
            cursor += 1
        }
        playback.cursor = cursor
        if cursor >= endFrame { playback.finished = true }
        return noErr
    }
}

#if os(macOS)
import CoreAudio

/// CoreAudio device enumeration for picking a USB interface on the Mac.
enum MacAudioDevices {
    struct Device: Identifiable, Hashable {
        let id: AudioDeviceID
        let name: String
        let inputs: Int
        let outputs: Int
        let isUSB: Bool
    }

    static func all() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard let name = name(of: id) else { return nil }
            return Device(id: id, name: name, inputs: channels(id, input: true), outputs: channels(id, input: false), isUSB: isUSB(id))
        }
    }

    static func defaultInput() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// Settable input volume elements: the main element, else per-channel (1, 2).
    private static func inputVolumeAddresses(_ id: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        func settable(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress? {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeInput,
                                                  mElement: element)
            var ok: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &addr), AudioObjectIsPropertySettable(id, &addr, &ok) == noErr, ok.boolValue else { return nil }
            return addr
        }
        if let main = settable(kAudioObjectPropertyElementMain) { return [main] }
        return [1, 2].compactMap { settable($0) }
    }

    static func inputVolume(of id: AudioDeviceID) -> Float? {
        guard var addr = inputVolumeAddresses(id).first else { return nil }
        var v: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func setInputVolume(of id: AudioDeviceID, _ value: Float) {
        for var addr in inputVolumeAddresses(id) {
            var v = Float32(value)
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        }
    }

    static func name(of id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let n = name else { return nil }
        return n.takeRetainedValue() as String
    }

    static func channels(_ id: AudioDeviceID, input: Bool) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func isUSB(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &t) == noErr else { return false }
        return t == kAudioDeviceTransportTypeUSB
    }
}
#endif
