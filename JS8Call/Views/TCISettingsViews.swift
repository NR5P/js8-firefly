import SwiftUI
import JS8TCI

/// The rows of Rig Control for TCI: the radios Bonjour finds, or a typed address and port.
struct TCIRigFields: View {
    @Binding private var settings: AppSettings
    @StateObject private var browser = TCIBrowser()

    init(settings: Binding<AppSettings>) {
        _settings = settings
    }

    var body: some View {
        if browser.denied, let absentRadio { absentRow(absentRadio) }
        // One row that is always there, so that it can start and stop the browser: rows come and go
        // with the radios, and a form drops those scrolled out of sight.
        VStack(alignment: .leading) {
            if browser.denied {
                Text("Allow Local Network for JS8 Firefly in the Settings app to find and reach TCI radios.")
                    .font(.caption).foregroundStyle(Theme.warn)
            } else {
                Text("Radios found")
            }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
        if !browser.denied {
            if let absentRadio { absentRow(absentRadio) }
            if browser.services.isEmpty {
                Text("Looking for TCI radios on this network…").font(.caption).foregroundStyle(Theme.dim)
            }
            ForEach(browser.services, id: \.self) { name in
                let chosen = settings.rig.tciService == name
                row(name, chosen: chosen) { settings.rig.tciService = chosen ? nil : name }
            }
        }
        LabeledContent("Address") {
            TextField("link705.local", text: address)
                .multilineTextAlignment(.trailing).font(Theme.mono(14))
                .autocorrectionDisabled()
        }
        LabeledContent("Port") {
            TextField("40001", value: port, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing).font(Theme.mono(14))
        }
        Toggle("Set USB/DATA mode on connect", isOn: $settings.rig.setDataModeOnConnect)
        Text("Receive, transmit and keying all go over this connection. Choose a radio found on the network, or type its address and port. TCI has no password: use it on a network you trust.")
            .font(.caption).foregroundStyle(Theme.dim)
    }

    /// The chosen radio when the list does not show it: the link still goes to it, so it must be seen.
    private var absentRadio: String? {
        guard let name = settings.rig.tciService, !name.isEmpty,
              browser.denied || !browser.services.contains(name) else { return nil }
        return name
    }

    private func absentRow(_ name: String) -> some View {
        row("\(name) (not found)", chosen: true) { settings.rig.tciService = nil }
    }

    private func row(_ title: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if chosen { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var address: Binding<String> {
        Binding(get: { settings.rig.tciHost ?? "" }, set: { text in
            let host = text.trimmingCharacters(in: .whitespacesAndNewlines)
            edit(\.tciHost, to: host.isEmpty ? nil : host, from: settings.rig.tciHost)
        })
    }

    private var port: Binding<UInt16> {
        Binding(get: { settings.rig.tciPort ?? TCI.defaultPort }, set: { port in
            edit(\.tciPort, to: port, from: settings.rig.tciPort ?? TCI.defaultPort)
        })
    }

    /// An edit un-chooses the radio from the list. A field also writes its old value back when it is
    /// left, which is no edit. Everything is set in one go, since each change of the settings reconnects.
    private func edit<Value: Equatable>(_ field: WritableKeyPath<RigSettings, Value?>, to new: Value?, from old: Value?) {
        guard new != old else { return }
        var rig = settings.rig
        rig[keyPath: field] = new
        rig.tciService = nil
        settings.rig = rig
    }
}

/// Audio & PTT with TCI chosen: only the settings that apply over TCI.
struct TCIAudioSection: View {
    @Binding var settings: AppSettings

    var body: some View {
        Section {
            Text("Audio and keying go over TCI (see Rig Control).")
            Stepper(value: $settings.tx.leadTime, in: 0...1, step: 0.05) {
                LabeledContent("PTT lead", value: "\(Int(settings.tx.leadTime * 1000)) ms")
            }
            Stepper(value: $settings.tx.tailTime, in: 0...1, step: 0.05) {
                LabeledContent("PTT tail", value: "\(Int(settings.tx.tailTime * 1000)) ms")
            }
            LabeledContent("TX audio level") {
                Slider(value: $settings.tx.outputLevel, in: 0.01...1)
            }
            Text("Set TX level so the radio's ALC barely moves. A TCI radio's power follows this level directly.")
                .font(.caption).foregroundStyle(Theme.dim)
            LabeledContent("Waterfall contrast") {
                // Right = more contrast = a narrower dB range from floor to white.
                Slider(value: Binding(get: { -settings.waterfallRangeDB }, set: { settings.waterfallRange = -$0 }),
                       in: -72 ... -16)
            }
            LabeledContent("Waterfall brightness") {
                Slider(value: $settings.waterfallBrightness, in: -20...20)
            }
        } header: {
            Label("Audio & PTT", systemImage: "waveform.circle")
        }
    }
}
