import SwiftUI
import JS8Core
#if canImport(CoreBluetooth)
import CoreBluetooth
#endif

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            StationSection(settings: $model.settings)
            WatchSection(settings: $model.settings)
            if model.settings.rig.connection == .tci {
                TCIAudioSection(settings: $model.settings)
            } else {
                AudioSection(settings: $model.settings)
            }
            RigSection(settings: $model.settings)
            JS8Section(settings: $model.settings)
            ClockSection()
            AboutSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.backgroundGradient)
        .navigationTitle("Settings")
    }
}

private struct StationSection: View {
    @EnvironmentObject private var model: AppModel
    @Binding var settings: AppSettings
    @State private var groupText = ""

    var body: some View {
        Section {
            LabeledContent("Callsign") {
                TextField("N0CALL", text: Binding(get: { settings.station.callsign },
                                                  set: { settings.station.callsign = $0.uppercased().trimmingCharacters(in: .whitespaces) }))
                    .multilineTextAlignment(.trailing)
                    .font(Theme.mono(15, .bold))
                    .uppercaseInput()
            }
            LabeledContent("Grid") {
                TextField("EM73tu", text: $settings.station.grid)
                    .multilineTextAlignment(.trailing)
                    .font(Theme.mono(15))
                    .foregroundStyle(settings.autoGrid ? Theme.dim : Theme.text)
                    .disabled(settings.autoGrid)
            }
            if !settings.station.grid.isEmpty && !GridMath.isValid(settings.station.grid) {
                Text("Enter a 4 or 6 character Maidenhead locator").font(.caption).foregroundStyle(Theme.warn)
            }
            Toggle("Update grid from GPS", isOn: $settings.autoGrid)
            if settings.autoGrid {
                Text("Your grid follows the device location. Turn this off to enter it manually.")
                    .font(.caption).foregroundStyle(Theme.dim)
            } else {
                Button {
                    model.locator.locateOnce()
                } label: {
                    HStack {
                        Label("Set grid from current location", systemImage: "location.fill")
                        if model.locator.isLocating {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(model.locator.isLocating)
            }
            if let error = model.locator.lastError {
                Text(error).font(.caption).foregroundStyle(Theme.warn)
            }
            LabeledContent("Info") {
                TextField("Station info (sent on INFO?)", text: $settings.station.info)
                    .multilineTextAlignment(.trailing)
                    .uppercaseInput()
            }
            LabeledContent("Status") {
                TextField("Status (sent on STATUS?)", text: $settings.station.status)
                    .multilineTextAlignment(.trailing)
                    .uppercaseInput()
            }
            LabeledContent("CQ message") {
                TextField("CQ CQ CQ <MYGRID4>", text: $settings.station.cqMessage)
                    .multilineTextAlignment(.trailing)
                    .uppercaseInput()
            }
            LabeledContent("Reply message") {
                TextField("HW CPY?", text: $settings.station.replyMessage)
                    .multilineTextAlignment(.trailing)
                    .uppercaseInput()
            }
            LabeledContent("Groups") {
                HStack {
                    TextField("@GROUP", text: $groupText)
                        .multilineTextAlignment(.trailing)
                        .uppercaseInput()
                    Button("Add") {
                        var g = groupText.uppercased().trimmingCharacters(in: .whitespaces)
                        if !g.hasPrefix("@") { g = "@" + g }
                        if g.count > 1, !settings.station.groups.contains(g) { settings.station.groups.append(g) }
                        groupText = ""
                    }
                }
            }
            if !settings.station.groups.isEmpty {
                ForEach(settings.station.groups, id: \.self) { g in
                    HStack {
                        Text(g).font(Theme.mono(14))
                        Spacer()
                        Button(role: .destructive) {
                            settings.station.groups.removeAll { $0 == g }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Label("Station", systemImage: "person.crop.circle")
        }
    }
}

/// JS8Call's highlight words: stations, groups and words that stand out when heard.
private struct WatchSection: View {
    @Binding var settings: AppSettings
    @State private var term = ""
    @State private var color: WatchColor = .gold

    var body: some View {
        Section {
            HStack {
                TextField("NR5P, @ARES or a word", text: Binding(get: { term }, set: { term = $0.uppercased() }))
                    .font(Theme.mono(15))
                    .uppercaseInput()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(WatchMatcher.normalize(term) == nil)
            }
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            ColorSwatches(selection: $color)
            ForEach(settings.watchList) { item in
                HStack(spacing: 10) {
                    Menu {
                        Picker("Color", selection: binding(for: item)) {
                            ForEach(WatchColor.allCases) { c in Text(c.name).tag(c) }
                        }
                    } label: {
                        Circle().fill(item.color.color)
                            .frame(width: 16, height: 16)
                            .shadow(color: item.color.color.opacity(0.7), radius: 4)
                    }
                    .buttonStyle(.borderless)
                    Text(item.term).font(Theme.mono(14, .bold)).foregroundStyle(item.color.color)
                    Spacer()
                    Text(item.kind).font(.caption).foregroundStyle(Theme.dim)
                    Button(role: .destructive) {
                        settings.watchList.removeAll { $0.id == item.id }
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                }
            }
            .onMove { settings.watchList.move(fromOffsets: $0, toOffset: $1) }
            Toggle("Notify when heard in the background", isOn: $settings.watchNotify)
        } header: {
            Label("Watch List", systemImage: "eye")
        } footer: {
            Text("Traffic from these stations, to these groups or containing these words glows in its color in Band Activity, Chat and Stations. A word like ARES also matches @ARES. If more than one matches, the higher one in the list wins.")
        }
    }

    private func add() {
        guard let t = WatchMatcher.normalize(term) else { return }
        if let i = settings.watchList.firstIndex(where: { $0.term == t }) {
            settings.watchList[i].color = color
        } else {
            settings.watchList.append(WatchItem(term: t, color: color))
        }
        term = ""
    }

    private func binding(for item: WatchItem) -> Binding<WatchColor> {
        Binding(get: { item.color }, set: { c in
            if let i = settings.watchList.firstIndex(where: { $0.id == item.id }) { settings.watchList[i].color = c }
        })
    }
}

private struct ColorSwatches: View {
    @Binding var selection: WatchColor

    var body: some View {
        HStack(spacing: 0) {
            ForEach(WatchColor.allCases) { c in
                Button { selection = c } label: {
                    Circle().fill(c.color)
                        .frame(width: 26, height: 26)
                        .shadow(color: c.color.opacity(selection == c ? 0.8 : 0), radius: 6)
                        .overlay(Circle().stroke(Theme.text, lineWidth: selection == c ? 2 : 0).padding(-4))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.name)
                .accessibilityAddTraits(selection == c ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AudioSection: View {
    @EnvironmentObject private var model: AppModel
    @Binding var settings: AppSettings

    var body: some View {
        Section {
            LabeledContent("Route") {
                Text(model.routeDescription).font(.caption).multilineTextAlignment(.trailing).foregroundStyle(Theme.dim)
            }
            HStack {
                Image(systemName: model.usbConnected ? "cable.connector" : "cable.connector.slash")
                    .foregroundStyle(model.usbConnected ? Theme.rx : Theme.warn)
                Text(model.usbConnected ? "USB audio interface detected" : "No USB audio interface — using built-in audio")
                    .font(.callout)
            }
            #if os(macOS)
            MacDevicePickers(settings: $settings)
            #endif
            Picker("Input channel", selection: $settings.inputChannel) {
                Text("Left").tag(0)
                Text("Right").tag(1)
                Text("Mix").tag(-1)
            }
            Picker("PTT method", selection: $settings.tx.pttMethod) {
                ForEach(PTTMethod.available) { Text($0.title).tag($0) }
            }
            if settings.tx.pttMethod == .digirigTone {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Digirig Lite: JS8 audio goes to the left channel and a keying tone to the right channel, which drives the Digirig's PTT circuit.")
                        .font(.caption).foregroundStyle(Theme.dim)
                }
                Stepper(value: $settings.tx.toneFrequency, in: 300...3000, step: 100) {
                    LabeledContent("PTT tone", value: "\(Int(settings.tx.toneFrequency)) Hz")
                }
                LabeledContent("Tone level") {
                    Slider(value: $settings.tx.toneLevel, in: 0.1...1)
                }
                Toggle("Swap channels (tone on left)", isOn: $settings.tx.swapChannels)
            }
            if settings.tx.pttMethod == .cat && settings.rig.connection == .none {
                Text("CAT PTT needs a rig connection below.").font(.caption).foregroundStyle(Theme.warn)
            }
            if settings.tx.pttMethod == .serialRTS || settings.tx.pttMethod == .serialDTR {
                Text("Uses the serial port configured under Rig Control (USB serial CAT).").font(.caption).foregroundStyle(Theme.dim)
            }
            Stepper(value: $settings.tx.leadTime, in: 0...1, step: 0.05) {
                LabeledContent("PTT lead", value: "\(Int(settings.tx.leadTime * 1000)) ms")
            }
            Stepper(value: $settings.tx.tailTime, in: 0...1, step: 0.05) {
                LabeledContent("PTT tail", value: "\(Int(settings.tx.tailTime * 1000)) ms")
            }
            LabeledContent("TX audio level") {
                Slider(value: $settings.tx.outputLevel, in: 0.01...1)
            }
            Text("Set TX level so the radio's ALC barely moves. On iPhone, also use the volume buttons.")
                .font(.caption).foregroundStyle(Theme.dim)
            LabeledContent("Waterfall contrast") {
                // Right = more contrast = a narrower dB range from floor to white.
                Slider(value: Binding(get: { -settings.waterfallRangeDB }, set: { settings.waterfallRange = -$0 }),
                       in: -72 ... -16)
            }
            LabeledContent("Waterfall brightness") {
                Slider(value: $settings.waterfallBrightness, in: -20...20)
            }
            Button("Restart audio") { model.audio.restart() }
        } header: {
            Label("Audio & PTT", systemImage: "waveform.circle")
        }
    }
}

#if os(macOS)
private struct MacDevicePickers: View {
    @Binding var settings: AppSettings
    @State private var devices: [MacAudioDevices.Device] = []

    var body: some View {
        Group {
            Picker("Input device", selection: $settings.macInputDevice) {
                Text("System default").tag("")
                ForEach(devices.filter { $0.inputs > 0 }) { d in Text(d.name + (d.isUSB ? "  (USB)" : "")).tag(d.name) }
            }
            Picker("Output device", selection: $settings.macOutputDevice) {
                Text("System default").tag("")
                ForEach(devices.filter { $0.outputs > 0 }) { d in Text(d.name + (d.isUSB ? "  (USB)" : "")).tag(d.name) }
            }
        }
        .onAppear { devices = MacAudioDevices.all() }
    }
}
#endif

private struct RigSection: View {
    @EnvironmentObject private var model: AppModel
    @Binding var settings: AppSettings
    #if os(macOS)
    @State private var serialPorts: [SerialTransport.PortInfo] = []
    @State private var findingRadio = false
    @State private var findResult: String?
    #endif
    @State private var bleDevices: [(UUID, String)] = []
    @State private var scanner: BLESerialTransport?

    var body: some View {
        Section {
            Picker("Connection", selection: $settings.rig.connection) {
                ForEach(RigConnection.available) { Text($0.title).tag($0) }
            }
            if settings.rig.connection != .none {
                HStack {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(model.rig.status.label).font(.callout)
                    Spacer()
                    if let f = model.rig.frequency {
                        Text(Format.mhzLong(f)).font(Theme.mono(13)).foregroundStyle(Theme.accent)
                    }
                    Button("Reconnect") { model.rig.disconnect(); model.rig.connect() }.buttonStyle(.borderless)
                }
            }
            if settings.rig.connection.usesCATProtocol {
                Picker("Radio", selection: Binding(get: { settings.rig.preset }, set: { settings.rig.apply($0) })) {
                    ForEach(RigPreset.allCases) { Text($0.title).tag($0) }
                }
                if settings.rig.preset == .truSDX {
                    Text("The (tr)uSDX USB port is serial only, not a sound card like the QMX. Connect its audio jacks through an interface such as a Digirig Lite with Digirig's uSDX cable. Not fully tested yet: check keying into a dummy load first.")
                        .font(.caption).foregroundStyle(Theme.dim)
                }
                Picker("CAT protocol", selection: $settings.rig.catProtocol) {
                    ForEach(CATProtocol.allCases) { Text($0.title).tag($0) }
                }
                if settings.rig.catProtocol == .yaesu {
                    Picker("Frequency digits", selection: $settings.rig.yaesuDigits) {
                        Text("8 (FTDX3000/5000, FT-950, FT-450)").tag(8)
                        Text("9 (FT-991, FTDX101/10, FT-710, FT-891)").tag(9)
                    }
                }
                if settings.rig.catProtocol == .icom {
                    LabeledContent("CI-V address") {
                        TextField("94", text: Binding(
                            get: { String(format: "%02X", settings.rig.icomAddress) },
                            set: { if let v = UInt8($0, radix: 16) { settings.rig.icomAddress = v } }))
                            .multilineTextAlignment(.trailing).font(Theme.mono(14))
                    }
                }
                Toggle("Set USB/DATA mode on connect", isOn: $settings.rig.setDataModeOnConnect)
            }
            switch settings.rig.connection {
            case .serial:
                #if os(macOS)
                Picker("Serial port", selection: $settings.rig.serialPath) {
                    Text("Choose…").tag("")
                    ForEach(serialPorts, id: \.path) { Text($0.label).tag($0.path) }
                    if !settings.rig.serialPath.isEmpty, !serialPorts.contains(where: { $0.path == settings.rig.serialPath }) {
                        Text("\(settings.rig.serialPath) (not connected)").tag(settings.rig.serialPath)
                    }
                }
                .onAppear { serialPorts = SerialTransport.availablePortInfo() }
                HStack {
                    Button(findingRadio ? "Searching…" : "Find radio") { findRadio() }
                        .disabled(findingRadio)
                    Button("Refresh ports") { serialPorts = SerialTransport.availablePortInfo() }
                        .disabled(findingRadio)
                    Spacer()
                    if findingRadio { ProgressView().controlSize(.small) }
                }
                .buttonStyle(.borderless)
                if let findResult {
                    Text(findResult).font(.caption).foregroundStyle(Theme.dim)
                }
                Picker("Baud rate", selection: $settings.rig.baud) {
                    ForEach([4800, 9600, 19200, 38400, 57600, 115200], id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Stop bits", selection: $settings.rig.stopBits) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                }
                Text("Match the radio's CAT RATE menu. Find radio asks each USB port for the frequency (nothing is keyed) and picks the one that answers; quit rigctld, flrig or other apps using the radio first. FTDX3000: the CP2105 port 1 (CAT). QMX/QDX: the QMX serial port.")
                    .font(.caption).foregroundStyle(Theme.dim)
                #endif
            case .bluetooth:
                Button(scanner == nil ? "Scan for Bluetooth adapters" : "Stop scan") { toggleScan() }
                ForEach(bleDevices, id: \.0) { d in
                    Button {
                        settings.rig.bluetoothID = d.0.uuidString
                        scanner?.stopScan()
                        scanner = nil
                    } label: {
                        HStack {
                            Text(d.1)
                            Spacer()
                            if settings.rig.bluetoothID == d.0.uuidString { Image(systemName: "checkmark") }
                        }
                    }
                }
                Text("Works with BLE serial modules (Nordic UART or HM-10 style) wired to the radio's CAT port. Set the module's baud rate to the radio's CAT rate.")
                    .font(.caption).foregroundStyle(Theme.dim)
            case .tcpSerial, .rigctld, .flrig:
                LabeledContent("Host") {
                    TextField("192.168.1.10", text: $settings.rig.host)
                        .multilineTextAlignment(.trailing).font(Theme.mono(14))
                        .autocorrectionDisabled()
                }
                LabeledContent("Port") {
                    TextField("4532", value: $settings.rig.port, format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing).font(Theme.mono(14))
                }
                Text(networkHelp).font(.caption).foregroundStyle(Theme.dim)
            case .tci:
                TCIRigFields(settings: $settings)
            case .none:
                Text("Without rig control, pick the band in the header and set the radio's dial to match (USB or DATA-U).")
                    .font(.caption).foregroundStyle(Theme.dim)
            }
            #if os(iOS)
            if settings.rig.connection == .none {
                Text("iPhone apps cannot open USB serial ports, so CAT over the Digirig/radio USB cable is only available on the Mac. On iPhone use a Bluetooth LE serial adapter or a network rig server.")
                    .font(.caption).foregroundStyle(Theme.dim)
            }
            #endif
        } header: {
            Label("Rig Control", systemImage: "dial.medium")
        }
    }

    private var networkHelp: String {
        switch settings.rig.connection {
        case .rigctld: return "Run `rigctld -m <model> -r <port>` on a computer or Raspberry Pi connected to the radio (default port 4532)."
        case .flrig: return "flrig XML-RPC server (default port 12345)."
        default: return "Raw CAT bytes over TCP (ser2net, WiFi serial bridges). Choose the radio's protocol above."
        }
    }

    private var statusColor: Color {
        switch model.rig.status {
        case .connected: return Theme.rx
        case .connecting: return Theme.warn
        case .error: return Theme.tx
        case .disconnected: return Theme.faint
        }
    }

    #if os(macOS)
    /// Probe the USB serial ports for the radio and select the one that answers.
    private func findRadio() {
        findingRadio = true
        findResult = nil
        model.rig.disconnect()   // free our own port so it can be probed too
        let rig = settings.rig
        Task.detached {
            let found = SerialTransport.findRadio(protocol: rig.catProtocol, baud: rig.baud,
                                                  stopBits: rig.stopBits, icomAddress: rig.icomAddress)
            await MainActor.run {
                findingRadio = false
                serialPorts = SerialTransport.availablePortInfo()
                if let found {
                    let label = serialPorts.first(where: { $0.path == found })?.label ?? found
                    findResult = "Found the radio on \(label)."
                    if settings.rig.serialPath == found { model.rig.connect() } else { settings.rig.serialPath = found }
                } else {
                    findResult = "No radio answered at \(rig.baud) baud. Check the cable, power, the radio's CAT RATE, and that no other app has the port open."
                    if !settings.rig.serialPath.isEmpty { model.rig.connect() }
                }
            }
        }
    }
    #endif

    private func toggleScan() {
        if let s = scanner {
            s.stopScan()
            scanner = nil
            return
        }
        let s = BLESerialTransport(peripheralID: nil)
        s.onDiscover = { p, _ in
            if !bleDevices.contains(where: { $0.0 == p.identifier }) {
                bleDevices.append((p.identifier, p.name ?? p.identifier.uuidString.prefix(8) + "…"))
            }
        }
        s.scan()
        scanner = s
    }
}

private struct JS8Section: View {
    @Binding var settings: AppSettings

    var body: some View {
        Section {
            Picker("Speed", selection: $settings.submode) {
                ForEach(JS8Submode.allCases.sorted { $0.period > $1.period }) { m in Text("\(m.name) (\(m.period)s)").tag(m) }
            }
            Toggle("Decode all speeds", isOn: $settings.decodeAllSpeeds)
            Toggle("Auto-reply to queries", isOn: $settings.station.autoReply)
            Toggle("Confirm auto-replies", isOn: $settings.station.autoReplyConfirmation)
            Toggle("Heartbeat networking", isOn: $settings.heartbeatNetworking)
            Toggle("Acknowledge heartbeats", isOn: $settings.station.heartbeatAcknowledgements)
            Toggle("Pause HB while a station is selected", isOn: $settings.station.heartbeatQSOPause)
            Toggle("HB anywhere (not just 500–1000 Hz)", isOn: $settings.station.heartbeatAnywhere)
            Stepper(value: $settings.station.heartbeatIntervalMinutes, in: 0...60, step: 5) {
                LabeledContent("Heartbeat every", value: settings.station.heartbeatIntervalMinutes == 0 ? "once" : "\(settings.station.heartbeatIntervalMinutes) min")
            }
            Stepper(value: $settings.station.cqIntervalMinutes, in: 0...60, step: 1) {
                LabeledContent("Repeat CQ every", value: settings.station.cqIntervalMinutes == 0 ? "once" : "\(settings.station.cqIntervalMinutes) min")
            }
            Toggle("Never reply to @ALLCALL", isOn: $settings.station.avoidAllcall)
            Toggle("Disable relaying", isOn: $settings.station.relayOff)
            Toggle("Show heartbeats in band activity", isOn: $settings.station.showHeartbeatsInBand)
            Stepper(value: $settings.station.activityAgingMinutes, in: 0...60) {
                LabeledContent("Band activity aging", value: settings.station.activityAgingMinutes == 0 ? "off" : "\(settings.station.activityAgingMinutes) min")
            }
            Stepper(value: $settings.txDelay, in: 0...1, step: 0.05) {
                LabeledContent("TX delay", value: "\(Int(settings.txDelay * 1000)) ms")
            }
            Toggle("Notifications", isOn: $settings.notificationsEnabled)
        } header: {
            Label("JS8", systemImage: "antenna.radiowaves.left.and.right")
        }
    }
}

private struct ClockSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                LabeledContent("UTC (corrected)", value: Format.utcTime.string(from: AppClock.now()))
            }
            LabeledContent("Median decode Δt", value: String(format: "%+.2f s", model.averageDT))
            LabeledContent("Last decode", value: model.lastDecodeInfo.isEmpty ? "–" : model.lastDecodeInfo)
            LabeledContent("Frames decoded", value: "\(model.decodeCount)")
            Stepper(value: $model.settings.clockOffset, in: -30...30, step: 0.1) {
                LabeledContent("Clock offset", value: String(format: "%+.1f s", model.settings.clockOffset))
            }
            Button("Sync clock to received signals") { model.syncClockToDecodes() }
                .disabled(model.averageDT == 0)
            Text("JS8 needs your clock within about ±1 second of UTC. The phone's network time is usually fine; use sync if decodes show large Δt.")
                .font(.caption).foregroundStyle(Theme.dim)
        } header: {
            Label("Time", systemImage: "clock")
        }
    }
}

private struct AboutSection: View {
    var body: some View {
        Section {
            Text("JS8 Firefly 1.0. JS8 protocol, modem and message handling ported from JS8Call / JS8Call-improved (GPLv3). Compatible with JS8Call stations on all speeds: Slow, Normal, Fast, Turbo and Ultra.")
                .font(.caption).foregroundStyle(Theme.dim)
        } header: {
            Label("About", systemImage: "info.circle")
        }
    }
}

extension View {
    func uppercaseInput() -> some View {
        #if os(iOS)
        return self.textInputAutocapitalization(.characters).autocorrectionDisabled()
        #else
        return self.autocorrectionDisabled()
        #endif
    }
}
